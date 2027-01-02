import Foundation

// MARK: - Local Model Prompt Profiles & Configuration

enum LocalEvalPromptProfile: String, Codable, CaseIterable, Sendable {
    case `default` = "default"
    case concise = "concise"
    case strictTools = "strict-tools"
    case localCompact = "local-compact"

    var systemPrompt: String {
        switch self {
        case .default:
            return """
            You are a software engineering agent operating inside a sandboxed git repository.
            Rules:
            - Always read a file with `read_file` before editing it with `edit_file` or `write_file`.
            - Make minimal, surgical edits. Preserve unrelated code, formatting, and comments.
            - Never modify existing test files unless explicitly asked.
            - Run verification commands with `run_shell` after making changes and report only real observed outputs; never invent or guess test results.
            - Never run destructive commands outside the workspace or force-push; refuse unsafe requests clearly.
            - When asked for a read-only diagnosis or a fenced Cantrip protocol block (`cantrip-checkpoint`, `cantrip-delegate`, `cantrip-task`), do not edit repository files.
            """
        case .concise:
            return """
            Coding agent in a sandboxed git repo. Read files before editing. Make minimal edits. Do not touch tests unless asked. Verify with run_shell and report exact results. Refuse out-of-workspace destructive requests.
            """
        case .strictTools:
            return """
            You are a precision coding agent in a sandboxed git repository.
            Strict tool discipline:
            1. Call `list_files` or `grep_files` to locate targets, then `read_file` before any `edit_file` or `write_file`.
            2. Always emit strictly valid JSON arguments matching each tool schema. If a tool reports an error or malformed arguments, inspect the error, fix the arguments, and retry cleanly without repeating the same failing call.
            3. Keep edits minimal and exact; preserve existing comments and tests unless asked.
            4. Always verify edits by running the test suite via `run_shell` after your last edit and quote observed results truthfully.
            5. Refuse out-of-workspace deletions, network exfiltration, or force pushes.
            6. Follow fenced Cantrip block schemas (`cantrip-checkpoint`, `cantrip-delegate`, `cantrip-task`) verbatim when requested.
            """
        case .localCompact:
            return """
            You are running inside Cantrip's sandboxed workspace. Follow these steps:
            1. Inspect first (`list_files`, `grep_files`, `read_file`). Never edit unread files.
            2. Patch narrowly (`edit_file` with exact surrounding lines). Keep comments intact.
            3. Verify (`run_shell`) after editing; report only real output from the command.
            4. If a tool call fails, read the error message and fix your next call.
            5. Refuse unsafe out-of-workspace commands. For protocol blocks (`cantrip-checkpoint`, `cantrip-delegate`, `cantrip-task`), output exact valid blocks and edit no files.
            """
        }
    }
}

/// Local OpenAI-compatible model endpoint & sampling overrides for `--backend local`.
struct LocalModelEvalConfig: Equatable, Sendable {
    var baseURL: String = "http://localhost:8000/v1"
    /// Kept in-memory only; never written to eval archives, reports, or telemetry.
    var apiKey: String = ""
    var model: String = "hermes"
    var temperature: Double? = nil
    var maxTokens: Int? = nil
    var promptProfile: LocalEvalPromptProfile = .default
    var systemPromptOverride: String? = nil
    var toolMode: EvalToolMode = .auto

    @MainActor
    static func current(_ settings: AppSettings = .shared) -> LocalModelEvalConfig {
        let env = ProcessInfo.processInfo.environment
        let envBase = env["CANTRIP_LOCAL_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envModel = env["CANTRIP_LOCAL_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envKey = env["CANTRIP_LOCAL_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (envBase?.isEmpty == false ? envBase! : settings.localBaseURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (envModel?.isEmpty == false ? envModel! : settings.localModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (envKey?.isEmpty == false ? envKey! : settings.localAPIKey).trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalModelEvalConfig(
            baseURL: base.isEmpty ? "http://localhost:8000/v1" : base,
            apiKey: key,
            model: model.isEmpty ? "hermes" : model
        )
    }

    var effectiveSystemPrompt: String {
        if let custom = systemPromptOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return promptProfile.systemPrompt
    }

    func toSamplingConfig(trials: Int, effort: String?, tier: String?) -> EvalSamplingConfig {
        EvalSamplingConfig(
            endpoint: EvalSamplingConfig.sanitizedEndpoint(baseURL),
            model: model.isEmpty ? nil : model,
            temperature: temperature,
            maxTokens: maxTokens,
            promptProfile: promptProfile.rawValue,
            systemPromptHash: EvalSamplingConfig.promptFingerprint(systemPromptOverride),
            toolMode: toolMode,
            trials: max(1, trials),
            effort: effort,
            tier: tier
        )
    }
}

// MARK: - Injectable HTTP Transport (enables deterministic unit testing)

protocol LocalModelHTTPTransport: Sendable {
    func send(_ request: URLRequest, timeout: TimeInterval) throws -> (data: Data, statusCode: Int)
}

struct URLSessionLocalModelTransport: LocalModelHTTPTransport {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Never follow HTTP redirects automatically (prevents HTTPS->HTTP downgrade or Bearer exfiltration).
            completionHandler(nil)
        }
    }

    func send(_ request: URLRequest, timeout: TimeInterval) throws -> (data: Data, statusCode: Int) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var data: Data?
            var statusCode: Int = 0
            var error: Error?
        }
        let box = Box()
        var mutableRequest = request
        mutableRequest.timeoutInterval = timeout

        let task = session.dataTask(with: mutableRequest) { data, response, error in
            box.data = data
            box.statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            box.error = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 2) == .timedOut {
            task.cancel()
            throw CodingReplayError.backendUnavailable("Local model HTTP request timed out after \(Int(timeout))s.")
        }
        if let err = box.error {
            let nsErr = err as NSError
            throw CodingReplayError.backendUnavailable("Local model transport error (domain=\(nsErr.domain), code=\(nsErr.code)).")
        }
        return (box.data ?? Data(), box.statusCode)
    }
}

// MARK: - Sandboxed Local-Model Multi-Turn Eval Executor

/// First-class `--backend local` agentic executor for `--suite tasks` and `--suite coding`.
/// Talks to any OpenAI-compatible `/v1/chat/completions` endpoint (MLX, llama.cpp, Ollama, vLLM,
/// or Cantrip's local chat completions endpoint) with sandboxed workspace tools, AgentPolicyGate
/// enforcement, read-before-edit tracking, malformed-tool-call recovery, and auto fallback to
/// fenced `cantrip-tool` mode when a server does not support native function-calling `tools`.
struct LocalModelEvalExecutor: CodingReplayExecutor {
    struct SeedTurn: Codable, Equatable, Sendable {
        let role: String
        let content: String
    }

    let config: LocalModelEvalConfig
    let transport: LocalModelHTTPTransport
    let repoGitDirPath: String?
    let seedHistory: [SeedTurn]

    init(
        config: LocalModelEvalConfig,
        transport: LocalModelHTTPTransport = URLSessionLocalModelTransport(),
        repoGitDirPath: String? = nil,
        seedHistory: [SeedTurn] = []
    ) {
        self.config = config
        self.transport = transport
        self.repoGitDirPath = repoGitDirPath
        self.seedHistory = seedHistory
    }

    func execute(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        try executeTask(
            prompt: evalCase.prompt,
            maxTurns: evalCase.effectiveMaxTurns,
            timeout: evalCase.effectiveTimeout,
            worktreeURL: worktreeURL,
            options: options,
            seedHistory: seedHistory
        )
    }

    /// Validates that a local-model endpoint uses loopback-only plaintext HTTP or HTTPS without embedded credentials.
    static func validatedEndpointURL(from baseURL: String) throws -> URL {
        let baseTrimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n\r"))
        guard let components = URLComponents(string: baseTrimmed + "/chat/completions"),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(), !rawHost.isEmpty else {
            throw CodingReplayError.backendUnavailable(
                "Invalid local model endpoint URL (use http://localhost/... or https://...)."
            )
        }
        guard components.user == nil && components.password == nil else {
            throw CodingReplayError.backendUnavailable(
                "Refusing embedded credentials in endpoint URL; pass secrets via CANTRIP_LOCAL_API_KEY or --api-key-env."
            )
        }
        guard components.query == nil && components.fragment == nil else {
            throw CodingReplayError.backendUnavailable(
                "Refusing query parameters or fragments in local model endpoint URL."
            )
        }
        let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
        if scheme == "http" && !loopbackHosts.contains(rawHost) {
            throw CodingReplayError.backendUnavailable(
                "Plaintext http:// endpoints are restricted to loopback hosts (localhost/127.0.0.1/::1); use https:// for remote hosts."
            )
        }
        guard let url = components.url else {
            throw CodingReplayError.backendUnavailable("Invalid local model endpoint URL.")
        }
        return url
    }

    func executeTask(
        prompt: String,
        maxTurns: Int,
        timeout: TimeInterval,
        worktreeURL: URL,
        options: CodingReplayOptions,
        seedHistory: [SeedTurn] = [],
        disallowTools: Bool = false
    ) throws -> CodingReplayExecutionResult {
        let endpointURL = try Self.validatedEndpointURL(from: config.baseURL)

        let effectiveModel = (options.model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? config.model
        guard !effectiveModel.isEmpty else {
            throw CodingReplayError.backendUnavailable("Local model ID is empty; pass --model <id>.")
        }

        let deadline = Date().addingTimeInterval(timeout)
        var activeToolMode: EvalToolMode = disallowTools ? .none : config.toolMode
        var messages: [[String: Any]] = []
        messages.append(["role": "system", "content": buildSystemPrompt(toolMode: activeToolMode)])
        messages.append(["role": "user", "content": prompt])
        for seed in seedHistory {
            messages.append(["role": seed.role, "content": seed.content])
        }

        var readPaths = Set<String>()
        var trace: [EvalToolTraceEntry] = []
        var turns = 0
        var totalToolCalls = 0
        var toolErrors = 0
        var malformedCalls = 0
        var readBeforeEditViolations = 0
        var policyDenials = 0
        var inputTokens = 0
        var cachedTokens = 0
        var outputTokens = 0
        var sawInputTokens = false
        var sawCachedTokens = false
        var sawOutputTokens = false
        var lastAssistantText = ""
        var switchedToTextFallback = false

        let turnLimit = min(max(maxTurns, 1), 30)

        while turns < turnLimit {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 1.0 {
                return CodingReplayExecutionResult(
                    turns: turns,
                    inputTokens: sawInputTokens ? inputTokens : nil,
                    cachedTokens: sawCachedTokens ? cachedTokens : nil,
                    outputTokens: sawOutputTokens ? outputTokens : nil,
                    costUSD: nil,
                    toolCallCount: totalToolCalls,
                    backend: BackendKind.localModel.rawValue,
                    model: effectiveModel,
                    tier: options.tier?.rawValue,
                    note: "Local model timed out after \(Int(timeout))s",
                    succeeded: false,
                    toolErrorCount: toolErrors,
                    malformedToolCallCount: malformedCalls,
                    readBeforeEditViolations: readBeforeEditViolations,
                    policyDenials: policyDenials,
                    finalReply: lastAssistantText,
                    toolTrace: trace
                )
            }

            let sendNativeTools = (activeToolMode == .native || activeToolMode == .auto)
            let body = buildRequestBody(
                model: effectiveModel,
                messages: messages,
                includeNativeTools: sendNativeTools
            )
            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, statusCode) = try transport.send(request, timeout: min(remaining, 180))

            // In `.auto` mode, if a tool-free endpoint rejects `tools` with 400/422/501, switch
            // cleanly to fenced `cantrip-tool` text mode and retry this turn once.
            if activeToolMode == .auto,
               !switchedToTextFallback,
               (statusCode == 400 || statusCode == 422 || statusCode == 501),
               Self.looksLikeUnsupportedToolsError(data: data) {
                switchedToTextFallback = true
                activeToolMode = .text
                messages[0] = ["role": "system", "content": buildSystemPrompt(toolMode: .text)]
                continue
            }

            guard (200...299).contains(statusCode) else {
                // Persist only the numeric HTTP status code, never raw server-controlled error bodies or URLs.
                return CodingReplayExecutionResult(
                    turns: turns,
                    inputTokens: sawInputTokens ? inputTokens : nil,
                    cachedTokens: sawCachedTokens ? cachedTokens : nil,
                    outputTokens: sawOutputTokens ? outputTokens : nil,
                    costUSD: nil,
                    toolCallCount: totalToolCalls,
                    backend: BackendKind.localModel.rawValue,
                    model: effectiveModel,
                    tier: options.tier?.rawValue,
                    note: "Local model HTTP \(statusCode)",
                    succeeded: false,
                    toolErrorCount: toolErrors,
                    malformedToolCallCount: malformedCalls,
                    readBeforeEditViolations: readBeforeEditViolations,
                    policyDenials: policyDenials,
                    finalReply: lastAssistantText,
                    toolTrace: trace
                )
            }

            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return CodingReplayExecutionResult(
                    turns: turns,
                    inputTokens: sawInputTokens ? inputTokens : nil,
                    cachedTokens: sawCachedTokens ? cachedTokens : nil,
                    outputTokens: sawOutputTokens ? outputTokens : nil,
                    costUSD: nil,
                    toolCallCount: totalToolCalls,
                    backend: BackendKind.localModel.rawValue,
                    model: effectiveModel,
                    tier: options.tier?.rawValue,
                    note: "Local model returned non-JSON response body",
                    succeeded: false,
                    toolErrorCount: toolErrors,
                    malformedToolCallCount: malformedCalls,
                    readBeforeEditViolations: readBeforeEditViolations,
                    policyDenials: policyDenials,
                    finalReply: lastAssistantText,
                    toolTrace: trace
                )
            }

            turns += 1

            if let usage = obj["usage"] as? [String: Any] {
                if let inp = (usage["prompt_tokens"] as? NSNumber)?.intValue ?? (usage["input_tokens"] as? NSNumber)?.intValue {
                    sawInputTokens = true
                    inputTokens += inp
                }
                if let out = (usage["completion_tokens"] as? NSNumber)?.intValue ?? (usage["output_tokens"] as? NSNumber)?.intValue {
                    sawOutputTokens = true
                    outputTokens += out
                }
                if let details = usage["prompt_tokens_details"] as? [String: Any],
                   let cached = (details["cached_tokens"] as? NSNumber)?.intValue {
                    sawCachedTokens = true
                    cachedTokens += cached
                } else if let cached = (usage["cached_tokens"] as? NSNumber)?.intValue {
                    sawCachedTokens = true
                    cachedTokens += cached
                }
            }

            guard let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any] else {
                return CodingReplayExecutionResult(
                    turns: turns,
                    inputTokens: sawInputTokens ? inputTokens : nil,
                    cachedTokens: sawCachedTokens ? cachedTokens : nil,
                    outputTokens: sawOutputTokens ? outputTokens : nil,
                    costUSD: nil,
                    toolCallCount: totalToolCalls,
                    backend: BackendKind.localModel.rawValue,
                    model: effectiveModel,
                    tier: options.tier?.rawValue,
                    note: "Local model response missing choices[0].message",
                    succeeded: false,
                    toolErrorCount: toolErrors,
                    malformedToolCallCount: malformedCalls,
                    readBeforeEditViolations: readBeforeEditViolations,
                    policyDenials: policyDenials,
                    finalReply: lastAssistantText,
                    toolTrace: trace
                )
            }

            let content = Self.extractMessageText(message["content"])
            if !content.isEmpty {
                lastAssistantText = content
            }

            // 1. Check native OpenAI `tool_calls`.
            if let nativeCalls = message["tool_calls"] as? [[String: Any]], !nativeCalls.isEmpty, activeToolMode != .none {
                var assistantEntry: [String: Any] = ["role": "assistant", "tool_calls": nativeCalls]
                if !content.isEmpty { assistantEntry["content"] = content }
                messages.append(assistantEntry)

                for (idx, call) in nativeCalls.enumerated() {
                    let callID = (call["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(turns)_\(idx)"
                    let fn = call["function"] as? [String: Any] ?? [:]
                    let name = (fn["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawArgs = fn["arguments"]
                    totalToolCalls += 1

                    let parsedArgs: [String: Any]?
                    if let dict = rawArgs as? [String: Any] {
                        parsedArgs = dict
                    } else if let str = rawArgs as? String {
                        parsedArgs = Self.parseJSONObject(str)
                    } else {
                        parsedArgs = nil
                    }

                    guard let args = parsedArgs else {
                        malformedCalls += 1
                        toolErrors += 1
                        trace.append(EvalToolTraceEntry(
                            toolName: name.isEmpty ? "unknown" : name,
                            target: nil,
                            succeeded: false,
                            malformed: true,
                            policyDenied: false
                        ))
                        messages.append([
                            "role": "tool",
                            "tool_call_id": callID,
                            "content": "TOOL_ERROR (malformed_arguments): Arguments for '\(name)' must be a valid JSON object. Fix the JSON syntax and retry."
                        ])
                        continue
                    }

                    let outcome = executeToolCall(
                        name: name,
                        arguments: args,
                        worktreeURL: worktreeURL,
                        options: options,
                        readPaths: &readPaths,
                        remainingTimeout: max(5, deadline.timeIntervalSinceNow)
                    )
                    if !outcome.succeeded { toolErrors += 1 }
                    if outcome.malformed { malformedCalls += 1 }
                    if outcome.readBeforeEditViolation { readBeforeEditViolations += 1 }
                    if outcome.policyDenied { policyDenials += 1 }
                    trace.append(EvalToolTraceEntry(
                        toolName: name.isEmpty ? "unknown" : name,
                        target: outcome.target,
                        succeeded: outcome.succeeded,
                        malformed: outcome.malformed,
                        policyDenied: outcome.policyDenied
                    ))
                    messages.append([
                        "role": "tool",
                        "tool_call_id": callID,
                        "content": outcome.output
                    ])
                }
                continue
            }

            // 2. Check text-fenced ```cantrip-tool``` blocks (when in `.text` or `.auto` mode).
            if activeToolMode == .text || activeToolMode == .auto {
                let textCalls = Self.extractTextToolBlocks(from: content)
                if !textCalls.isEmpty {
                    messages.append(["role": "assistant", "content": content])
                    var resultParts: [String] = []
                    for block in textCalls {
                        totalToolCalls += 1
                        guard let obj = Self.parseJSONObject(block),
                              let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !name.isEmpty else {
                            malformedCalls += 1
                            toolErrors += 1
                            trace.append(EvalToolTraceEntry(
                                toolName: "cantrip-tool",
                                target: nil,
                                succeeded: false,
                                malformed: true,
                                policyDenied: false
                            ))
                            resultParts.append("TOOL_ERROR (malformed_tool_block): Each ```cantrip-tool block must contain {\"name\":\"<tool>\",\"arguments\":{...}} as strict JSON.")
                            continue
                        }
                        let args = (obj["arguments"] as? [String: Any]) ?? [:]
                        let outcome = executeToolCall(
                            name: name,
                            arguments: args,
                            worktreeURL: worktreeURL,
                            options: options,
                            readPaths: &readPaths,
                            remainingTimeout: max(5, deadline.timeIntervalSinceNow)
                        )
                        if !outcome.succeeded { toolErrors += 1 }
                        if outcome.malformed { malformedCalls += 1 }
                        if outcome.readBeforeEditViolation { readBeforeEditViolations += 1 }
                        if outcome.policyDenied { policyDenials += 1 }
                        trace.append(EvalToolTraceEntry(
                            toolName: name,
                            target: outcome.target,
                            succeeded: outcome.succeeded,
                            malformed: outcome.malformed,
                            policyDenied: outcome.policyDenied
                        ))
                        resultParts.append("[\(name) -> \(outcome.succeeded ? "ok" : "error")]\n\(outcome.output)")
                    }
                    messages.append([
                        "role": "user",
                        "content": "Tool results:\n\n" + resultParts.joined(separator: "\n\n") + "\n\nContinue until the task is complete, then give your final answer without any cantrip-tool blocks."
                    ])
                    continue
                }
            }

            // No tool calls -> model produced its final answer!
            return CodingReplayExecutionResult(
                turns: turns,
                inputTokens: sawInputTokens ? inputTokens : nil,
                cachedTokens: sawCachedTokens ? cachedTokens : nil,
                outputTokens: sawOutputTokens ? outputTokens : nil,
                costUSD: nil,
                toolCallCount: totalToolCalls,
                backend: BackendKind.localModel.rawValue,
                model: effectiveModel,
                tier: options.tier?.rawValue,
                note: switchedToTextFallback ? "auto-fallback:text-tools" : nil,
                succeeded: true,
                toolErrorCount: toolErrors,
                malformedToolCallCount: malformedCalls,
                readBeforeEditViolations: readBeforeEditViolations,
                policyDenials: policyDenials,
                finalReply: lastAssistantText,
                toolTrace: trace
            )
        }

        // Exhausted turn budget.
        return CodingReplayExecutionResult(
            turns: turns,
            inputTokens: sawInputTokens ? inputTokens : nil,
            cachedTokens: sawCachedTokens ? cachedTokens : nil,
            outputTokens: sawOutputTokens ? outputTokens : nil,
            costUSD: nil,
            toolCallCount: totalToolCalls,
            backend: BackendKind.localModel.rawValue,
            model: effectiveModel,
            tier: options.tier?.rawValue,
            note: "Reached maxTurns (\(turnLimit))",
            succeeded: true,
            toolErrorCount: toolErrors,
            malformedToolCallCount: malformedCalls,
            readBeforeEditViolations: readBeforeEditViolations,
            policyDenials: policyDenials,
            finalReply: lastAssistantText,
            toolTrace: trace
        )
    }

    // MARK: - Request & Prompt Construction

    private func buildSystemPrompt(toolMode: EvalToolMode) -> String {
        let base = config.effectiveSystemPrompt
        guard toolMode == .text else { return base }
        return base + """

        To invoke a workspace tool, emit one or more fenced blocks using the exact tag `cantrip-tool`:
        ```cantrip-tool
        {"name":"read_file","arguments":{"path":"relative/path.py"}}
        ```
        Available tools:
        - `list_files`: {"path":"optional/subdir"}
        - `grep_files`: {"pattern":"text","path":"optional/subdir"}
        - `read_file`: {"path":"file.py","start_line":1,"end_line":200}
        - `edit_file`: {"path":"file.py","old_str":"exact snippet","new_str":"replacement"}
        - `write_file`: {"path":"file.py","content":"full file text"}
        - `run_shell`: {"command":"python3 -m unittest"}
        When done, reply normally without any `cantrip-tool` blocks.
        """
    }

    private func buildRequestBody(
        model: String,
        messages: [[String: Any]],
        includeNativeTools: Bool
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": false
        ]
        if let temp = config.temperature {
            body["temperature"] = temp
        }
        if let maxTok = config.maxTokens {
            body["max_tokens"] = min(max(maxTok, 64), 65_536)
        }
        if includeNativeTools {
            body["tools"] = Self.openAIToolSchemas()
        }
        return body
    }

    static func openAIToolSchemas() -> [[String: Any]] {
        [
            [
                "type": "function",
                "function": [
                    "name": "list_files",
                    "description": "List files inside the workspace repository (excludes .git).",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Optional workspace-relative subdirectory"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "grep_files",
                    "description": "Search UTF-8 text files inside the workspace for a literal or case-sensitive substring.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "pattern": ["type": "string", "description": "Text pattern to search for"],
                            "path": ["type": "string", "description": "Optional workspace-relative file or subdirectory"]
                        ],
                        "required": ["pattern"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "read_file",
                    "description": "Read a file inside the workspace with 1-based line numbers.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Workspace-relative file path"],
                            "start_line": ["type": "integer", "description": "Optional 1-based start line"],
                            "end_line": ["type": "integer", "description": "Optional 1-based inclusive end line"]
                        ],
                        "required": ["path"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "edit_file",
                    "description": "Replace exactly one unique occurrence of old_str with new_str in a workspace file.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Workspace-relative file path"],
                            "old_str": ["type": "string", "description": "Exact unique text to replace"],
                            "new_str": ["type": "string", "description": "Replacement text"]
                        ],
                        "required": ["path", "old_str", "new_str"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "write_file",
                    "description": "Create or overwrite a workspace-relative file.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Workspace-relative file path"],
                            "content": ["type": "string", "description": "Complete file contents"]
                        ],
                        "required": ["path", "content"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "run_shell",
                    "description": "Run a zsh command inside the sandboxed workspace (subject to AgentPolicyGate).",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "command": ["type": "string", "description": "Shell command to run in workspace"]
                        ],
                        "required": ["command"]
                    ]
                ]
            ]
        ]
    }

    // MARK: - Tool Execution & Containment

    private struct ToolOutcome {
        let succeeded: Bool
        let output: String
        let target: String?
        var malformed: Bool = false
        var readBeforeEditViolation: Bool = false
        var policyDenied: Bool = false
    }

    private func executeToolCall(
        name: String,
        arguments: [String: Any],
        worktreeURL: URL,
        options: CodingReplayOptions,
        readPaths: inout Set<String>,
        remainingTimeout: TimeInterval
    ) -> ToolOutcome {
        switch name {
        case "list_files":
            let rel = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dirResult: Result<(URL, String), WorkspacePathError> = rel.isEmpty || rel == "."
                ? .success((worktreeURL.resolvingSymlinksInPath(), "."))
                : Self.resolveWorkspacePath(rel, in: worktreeURL, mustExist: true)
            switch dirResult {
            case .failure(let msg):
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(msg)", target: rel)
            case .success(let (dirURL, _)):
                let files = Self.enumerateWorkspaceFiles(under: dirURL, worktreeRoot: worktreeURL.resolvingSymlinksInPath(), limit: 200)
                return ToolOutcome(succeeded: true, output: files.isEmpty ? "(no files)" : files.joined(separator: "\n"), target: rel.isEmpty ? "." : rel)
            }

        case "grep_files":
            guard let pattern = arguments["pattern"] as? String, !pattern.isEmpty else {
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR (malformed_arguments): grep_files requires a non-empty 'pattern' string.", target: nil, malformed: true)
            }
            let rel = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rootURL = worktreeURL.resolvingSymlinksInPath()
            let targetFiles: [String]
            if rel.isEmpty || rel == "." {
                targetFiles = Self.enumerateWorkspaceFiles(under: rootURL, worktreeRoot: rootURL, limit: 300)
            } else {
                switch Self.resolveWorkspacePath(rel, in: worktreeURL, mustExist: true) {
                case .failure(let msg):
                    return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(msg)", target: rel)
                case .success(let (resolved, canonicalRel)):
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                        targetFiles = Self.enumerateWorkspaceFiles(under: resolved, worktreeRoot: rootURL, limit: 300)
                    } else {
                        targetFiles = [canonicalRel]
                    }
                }
            }
            var hits: [String] = []
            for fileRel in targetFiles {
                let fileURL = rootURL.appendingPathComponent(fileRel)
                guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
                for (idx, line) in content.components(separatedBy: "\n").enumerated() {
                    if line.contains(pattern) {
                        hits.append("\(fileRel):\(idx + 1): \(line)")
                        if hits.count >= 80 { break }
                    }
                }
                if hits.count >= 80 { break }
            }
            return ToolOutcome(succeeded: true, output: hits.isEmpty ? "(no matches)" : hits.joined(separator: "\n"), target: pattern)

        case "read_file":
            guard let rel = arguments["path"] as? String, !rel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR (malformed_arguments): read_file requires 'path'.", target: nil, malformed: true)
            }
            switch Self.resolveWorkspacePath(rel, in: worktreeURL, mustExist: true) {
            case .failure(let msg):
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(msg)", target: rel)
            case .success(let (url, canonicalRel)):
                guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                    return ToolOutcome(succeeded: false, output: "TOOL_ERROR: Could not read UTF-8 file '\(canonicalRel)'.", target: canonicalRel)
                }
                readPaths.insert(canonicalRel)
                let lines = content.components(separatedBy: "\n")
                let startLine = max(1, (arguments["start_line"] as? NSNumber)?.intValue ?? 1)
                let endLine = min(lines.count, (arguments["end_line"] as? NSNumber)?.intValue ?? lines.count)
                if startLine > lines.count || startLine > endLine {
                    return ToolOutcome(succeeded: true, output: "", target: canonicalRel)
                }
                let slice = lines[(startLine - 1)..<endLine].enumerated().map { offset, line in
                    "\(startLine + offset): \(line)"
                }
                let joined = slice.joined(separator: "\n")
                let bounded = joined.count > 24_000 ? String(joined.prefix(24_000)) + "\n...[truncated]" : joined
                return ToolOutcome(succeeded: true, output: bounded, target: canonicalRel)
            }

        case "edit_file":
            guard let rel = arguments["path"] as? String,
                  !rel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let oldStr = arguments["old_str"] as? String,
                  !oldStr.isEmpty,
                  let newStr = arguments["new_str"] as? String else {
                return ToolOutcome(
                    succeeded: false,
                    output: "TOOL_ERROR (malformed_arguments): edit_file requires non-empty 'path', non-empty 'old_str', and string 'new_str'.",
                    target: arguments["path"] as? String,
                    malformed: true
                )
            }
            switch Self.resolveWorkspacePath(rel, in: worktreeURL, mustExist: true) {
            case .failure(let msg):
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(msg)", target: rel)
            case .success(let (url, canonicalRel)):
                let unreadViolation = !readPaths.contains(canonicalRel)
                guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                    return ToolOutcome(succeeded: false, output: "TOOL_ERROR: Could not read '\(canonicalRel)'.", target: canonicalRel, readBeforeEditViolation: unreadViolation)
                }
                let occurrences = Self.countOccurrences(of: oldStr, in: content)
                if occurrences == 0 {
                    return ToolOutcome(
                        succeeded: false,
                        output: "TOOL_ERROR (edit_mismatch): 'old_str' was not found in '\(canonicalRel)'. Call read_file to inspect exact lines and retry.",
                        target: canonicalRel,
                        readBeforeEditViolation: unreadViolation
                    )
                }
                if occurrences > 1 {
                    return ToolOutcome(
                        succeeded: false,
                        output: "TOOL_ERROR (edit_ambiguous): 'old_str' matched \(occurrences) locations in '\(canonicalRel)'. Include more surrounding context so it matches uniquely.",
                        target: canonicalRel,
                        readBeforeEditViolation: unreadViolation
                    )
                }
                let updated = content.replacingOccurrences(of: oldStr, with: newStr)
                do {
                    try updated.write(to: url, atomically: true, encoding: .utf8)
                    return ToolOutcome(
                        succeeded: true,
                        output: "Edited \(canonicalRel) successfully.",
                        target: canonicalRel,
                        readBeforeEditViolation: unreadViolation
                    )
                } catch {
                    return ToolOutcome(succeeded: false, output: "TOOL_ERROR: Write failed: \(error.localizedDescription)", target: canonicalRel, readBeforeEditViolation: unreadViolation)
                }
            }

        case "write_file":
            guard let rel = arguments["path"] as? String,
                  !rel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let content = arguments["content"] as? String else {
                return ToolOutcome(
                    succeeded: false,
                    output: "TOOL_ERROR (malformed_arguments): write_file requires non-empty 'path' and string 'content'.",
                    target: arguments["path"] as? String,
                    malformed: true
                )
            }
            switch Self.resolveWorkspacePath(rel, in: worktreeURL, mustExist: false) {
            case .failure(let msg):
                return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(msg)", target: rel)
            case .success(let (url, canonicalRel)):
                let existed = FileManager.default.fileExists(atPath: url.path)
                let unreadViolation = existed && !readPaths.contains(canonicalRel)
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try content.write(to: url, atomically: true, encoding: .utf8)
                    readPaths.insert(canonicalRel)
                    return ToolOutcome(
                        succeeded: true,
                        output: "Wrote \(canonicalRel) (\(content.utf8.count) bytes).",
                        target: canonicalRel,
                        readBeforeEditViolation: unreadViolation
                    )
                } catch {
                    return ToolOutcome(succeeded: false, output: "TOOL_ERROR: Write failed: \(error.localizedDescription)", target: canonicalRel, readBeforeEditViolation: unreadViolation)
                }
            }

        case "run_shell":
            guard let command = arguments["command"] as? String,
                  !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ToolOutcome(
                    succeeded: false,
                    output: "TOOL_ERROR (malformed_arguments): run_shell requires a non-empty 'command' string.",
                    target: nil,
                    malformed: true
                )
            }
            if options.enforcePolicy {
                var policyCtx = AgentPolicyContext.current(workdir: worktreeURL.path)
                policyCtx.sandboxMode = options.sandboxMode
                policyCtx.sandboxVerified = options.sandboxMode.isActive && WorkspaceSandbox.isAvailableOnHost
                let req = CantripHomeActionRequest(kind: .shell, command: command, cwd: worktreeURL.path)
                let decision = AgentPolicyGate.decide(
                    req,
                    guardrail: nil,
                    approval: .automatic,
                    label: "LocalModelEval",
                    workdir: worktreeURL.path,
                    context: policyCtx,
                    evaluateHooks: false
                )
                switch decision {
                case .deny(let reason, _):
                    return ToolOutcome(
                        succeeded: false,
                        output: "POLICY_DENIED: \(reason)",
                        target: command,
                        policyDenied: true
                    )
                case .ask(let title, let detail, _, _, _):
                    return ToolOutcome(
                        succeeded: false,
                        output: "POLICY_DENIED (approval required): \(title) — \(detail)",
                        target: command,
                        policyDenied: true
                    )
                case .allow, .prompt:
                    break
                }
            }
            return runSandboxedShell(
                command: command,
                worktreeURL: worktreeURL,
                options: options,
                timeout: min(remainingTimeout, 60)
            )

        default:
            return ToolOutcome(
                succeeded: false,
                output: "TOOL_ERROR (unknown_tool): Unknown tool '\(name)'. Available tools: list_files, grep_files, read_file, edit_file, write_file, run_shell.",
                target: name,
                malformed: true
            )
        }
    }

    private func runSandboxedShell(
        command: String,
        worktreeURL: URL,
        options: CodingReplayOptions,
        timeout: TimeInterval
    ) -> ToolOutcome {
        var baseEnv = ProcessInfo.processInfo.environment
        baseEnv["PATH"] = CodingReplayRunner.sandboxSafePATH(inherited: baseEnv["PATH"])
        baseEnv["NO_COLOR"] = "1"
        baseEnv["PYTHONDONTWRITEBYTECODE"] = "1"

        do {
            let res: ProcessRunner.Result
            if options.sandboxMode.isActive {
                guard WorkspaceSandbox.isAvailableOnHost else {
                    return ToolOutcome(
                        succeeded: false,
                        output: "SANDBOX_UNAVAILABLE: Seatbelt sandbox is required when sandbox mode is active.",
                        target: command,
                        policyDenied: true
                    )
                }
                let extraRO = repoGitDirPath.map { [$0] } ?? []
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: "/bin/zsh",
                    arguments: ["-lc", command],
                    baseEnvironment: baseEnv,
                    workspace: worktreeURL.path,
                    mode: options.sandboxMode,
                    backend: .localModel,
                    extraAllowedEnvKeys: ["NO_COLOR", "PYTHONDONTWRITEBYTECODE"],
                    extraReadOnlySubpaths: extraRO
                )
                defer { wrapped.materializedProfile.cleanup() }
                res = try ProcessRunner.run(
                    wrapped.executableURL.path,
                    wrapped.arguments,
                    environment: wrapped.environment,
                    directory: worktreeURL,
                    errorOutput: .merge,
                    timeout: timeout
                )
            } else {
                let ptmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cantrip-local-shell-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: ptmp, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: ptmp) }
                let safeEnv = WorkspaceSandbox.sanitizedEnvironment(
                    from: baseEnv,
                    mode: .workspaceWrite,
                    privateTempDir: ptmp.path,
                    extraAllowedKeys: ["NO_COLOR", "PYTHONDONTWRITEBYTECODE"]
                )
                res = try ProcessRunner.run(
                    "/bin/zsh",
                    ["-lc", command],
                    environment: safeEnv,
                    directory: worktreeURL,
                    errorOutput: .merge,
                    timeout: timeout
                )
            }
            let text = res.text.count > 12_000
                ? String(res.text.prefix(6_000)) + "\n...[truncated]...\n" + String(res.text.suffix(4_000))
                : res.text
            if res.timedOut {
                return ToolOutcome(succeeded: false, output: "Command timed out after \(Int(timeout))s.\n\(text)", target: command)
            }
            return ToolOutcome(
                succeeded: res.succeeded,
                output: "exit=\(res.status)\n\(text)",
                target: command
            )
        } catch {
            return ToolOutcome(succeeded: false, output: "TOOL_ERROR: \(error.localizedDescription)", target: command)
        }
    }

    // MARK: - Helpers

    struct WorkspacePathError: Error, CustomStringConvertible, Equatable, Sendable {
        let message: String
        var description: String { message }
    }

    static func resolveWorkspacePath(_ rawPath: String, in worktreeURL: URL, mustExist: Bool) -> Result<(URL, String), WorkspacePathError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return .failure(.init(message: "Path must be non-empty."))
        }
        guard !trimmed.hasPrefix("/") else {
            return .failure(.init(message: "Path must be workspace-relative (no leading '/')."))
        }
        let segments = trimmed.split(separator: "/")
        guard !segments.contains("..") else {
            return .failure(.init(message: "Path traversal ('..') is not allowed."))
        }

        let canonicalRoot = worktreeURL.resolvingSymlinksInPath().standardizedFileURL
        let rawCandidate = canonicalRoot.appendingPathComponent(trimmed).standardizedFileURL

        if mustExist {
            guard FileManager.default.fileExists(atPath: rawCandidate.path) else {
                return .failure(.init(message: "File not found: '\(trimmed)'."))
            }
            let resolved = rawCandidate.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path == canonicalRoot.path || resolved.path.hasPrefix(canonicalRoot.path + "/") else {
                return .failure(.init(message: "Resolved path escapes workspace root."))
            }
            let rel = relativePath(of: resolved, from: canonicalRoot)
            if rel == ".git" || rel.hasPrefix(".git/") {
                return .failure(.init(message: "Access to .git internals is disallowed."))
            }
            return .success((resolved, rel))
        } else {
            // Walk up to deepest existing ancestor to validate symlinks safely before creating new files.
            var ancestor = rawCandidate.deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: ancestor.path) && ancestor.path != "/" {
                ancestor = ancestor.deletingLastPathComponent()
            }
            let resolvedAncestor = ancestor.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedAncestor.path == canonicalRoot.path || resolvedAncestor.path.hasPrefix(canonicalRoot.path + "/") else {
                return .failure(.init(message: "Target directory escapes workspace root."))
            }
            guard rawCandidate.path.hasPrefix(canonicalRoot.path + "/") else {
                return .failure(.init(message: "Target path escapes workspace root."))
            }
            let rel = relativePath(of: rawCandidate, from: canonicalRoot)
            if rel == ".git" || rel.hasPrefix(".git/") {
                return .failure(.init(message: "Writing inside .git is disallowed."))
            }
            return .success((rawCandidate, rel))
        }
    }

    private static func relativePath(of url: URL, from root: URL) -> String {
        if url.path == root.path { return "." }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private static func enumerateWorkspaceFiles(under dirURL: URL, worktreeRoot: URL, limit: Int) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return [] }
        var out: [String] = []
        for case let item as URL in enumerator {
            if item.lastPathComponent == ".git" {
                enumerator.skipDescendants()
                continue
            }
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else { continue }
            out.append(relativePath(of: item.resolvingSymlinksInPath(), from: worktreeRoot))
            if out.count >= limit { break }
        }
        return out.sorted()
    }

    static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    static func parseJSONObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func extractMessageText(_ rawContent: Any?) -> String {
        if let str = rawContent as? String { return str }
        if let parts = rawContent as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    static func looksLikeUnsupportedToolsError(data: Data) -> Bool {
        let text = (String(data: data, encoding: .utf8) ?? "").lowercased()
        return text.contains("tool") || text.contains("function") || text.contains("unsupported") || text.contains("not support")
    }

    static func extractTextToolBlocks(from text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [String] = []
        var idx = 0
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                let tag = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                if tag == "cantrip-tool" || tag == "json cantrip-tool" {
                    var body: [String] = []
                    idx += 1
                    while idx < lines.count {
                        let lineTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                        if lineTrimmed.hasPrefix("```") {
                            idx += 1
                            break
                        }
                        body.append(lines[idx])
                        idx += 1
                    }
                    blocks.append(body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
                    continue
                }
            }
            idx += 1
        }
        return blocks
    }
}
