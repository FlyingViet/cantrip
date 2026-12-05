import Foundation

// Dual-Brain Streaming Voice Orchestrator (Fast Copilot Voice Brain + Main Copilot Delegation).
//
// Keeps a single warm GitHub Copilot SDK session on Cantrip's `.fast` model tier (e.g.
// `claude-haiku-5.5` low effort) for fluid ~1 s spoken turns and direct read-only MCP tool lookups
// (`homelab`, `personal`, `spotify` read-only, `kiwi`, `web_search`/`web_fetch`), while delegating
// write actions, coding, builds, and deep multi-step requests asynchronously to the main Cantrip
// Home or Familiar Copilot session via `[[DELEGATE: ...]]`.

// MARK: - Streaming Sentence & Delegation Tag Parser

/// Parses streamed LLM text deltas into natural spoken sentences for low-latency Kokoro TTS while
/// stripping `[[DELEGATE: ...]]` directives cleanly so control syntax is never spoken or displayed.
struct DuplexVoiceStreamParser: Sendable {
    struct Output: Equatable, Sendable {
        var sentences: [String] = []
        var delegations: [String] = []
        var visibleTranscript: String = ""
    }

    private static let openMarker = "[[DELEGATE:"
    private static let closeMarker = "]]"

    private var insideTag = false
    private var tagBuffer = ""
    private var candidatePrefix = ""
    private var pendingSpeech = ""
    private var visible = ""

    var visibleTranscript: String {
        visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func append(_ delta: String) -> Output {
        guard !delta.isEmpty else { return Output(visibleTranscript: visibleTranscript) }
        var out = Output()
        for ch in delta {
            consumeCharacter(ch, into: &out)
        }
        extractReadySentences(into: &out, flushAll: false)
        out.visibleTranscript = visibleTranscript
        return out
    }

    mutating func finish() -> Output {
        var out = Output()
        if insideTag {
            let prompt = tagBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty { out.delegations.append(prompt) }
            insideTag = false
            tagBuffer = ""
        } else if !candidatePrefix.isEmpty {
            appendSpokenText(candidatePrefix)
            candidatePrefix = ""
        }
        extractReadySentences(into: &out, flushAll: true)
        out.visibleTranscript = visibleTranscript
        return out
    }

    private mutating func consumeCharacter(_ ch: Character, into out: inout Output) {
        if insideTag {
            tagBuffer.append(ch)
            if tagBuffer.hasSuffix(Self.closeMarker) {
                let rawPrompt = String(tagBuffer.dropLast(Self.closeMarker.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawPrompt.isEmpty { out.delegations.append(rawPrompt) }
                tagBuffer = ""
                insideTag = false
            }
            return
        }

        if !candidatePrefix.isEmpty {
            let combined = candidatePrefix + String(ch)
            if combined == Self.openMarker {
                candidatePrefix = ""
                insideTag = true
                tagBuffer = ""
                return
            }
            if Self.openMarker.hasPrefix(combined) {
                candidatePrefix = combined
                return
            }
            // False alarm (e.g. a normal `[link](url)` bracket): flush buffered prefix as text.
            appendSpokenText(candidatePrefix)
            candidatePrefix = ""
            if ch == "[" {
                candidatePrefix = "["
            } else {
                appendSpokenText(String(ch))
            }
            return
        }

        if ch == "[" {
            candidatePrefix = "["
        } else {
            appendSpokenText(String(ch))
        }
    }

    private mutating func appendSpokenText(_ text: String) {
        pendingSpeech.append(contentsOf: text)
        visible.append(contentsOf: text)
    }

    private mutating func extractReadySentences(into out: inout Output, flushAll: Bool) {
        while true {
            if let splitIndex = findSentenceSplitIndex(in: pendingSpeech) {
                let head = String(pendingSpeech[..<splitIndex])
                pendingSpeech = String(pendingSpeech[splitIndex...])
                let cleaned = Self.sanitizeForSpeech(head)
                if !cleaned.isEmpty { out.sentences.append(cleaned) }
            } else {
                break
            }
        }
        if flushAll {
            let tail = Self.sanitizeForSpeech(pendingSpeech)
            pendingSpeech = ""
            if !tail.isEmpty { out.sentences.append(tail) }
        }
    }

    /// Finds the end index (after punctuation + trailing whitespace) of the earliest ready spoken
    /// sentence/clause, avoiding splits inside decimals (`3.5`) or short abbreviations (`Dr.`).
    private func findSentenceSplitIndex(in text: String) -> String.Index? {
        let chars = Array(text)
        let count = chars.count
        guard count >= 8 else { return nil }

        // Pass 1: hard sentence boundaries (. ! ? or newline) followed by whitespace/newline.
        for i in 0..<(count - 1) {
            let c = chars[i]
            let next = chars[i + 1]
            if c == "\n" {
                let prefix = String(chars[0..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.count >= 12 {
                    return text.index(text.startIndex, offsetBy: i + 1)
                }
                continue
            }
            guard (c == "." || c == "!" || c == "?"), (next == " " || next == "\n" || next == "\t") else {
                continue
            }
            if c == "." {
                // Skip decimals like `3.5` (next isn't digit here since next is whitespace, but guard `1.` list items)
                if i > 0, chars[i - 1].isNumber, i <= 3 { continue }
                let wordBefore = trailingWord(in: chars, endingBefore: i).lowercased()
                if Self.abbreviations.contains(wordBefore) { continue }
            }
            let prefix = String(chars[0...i]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 12 {
                return text.index(text.startIndex, offsetBy: i + 2)
            }
        }

        // Pass 2: long run-on sentence (>130 chars) -> split at a natural clause boundary.
        if count >= 130 {
            for i in stride(from: min(count - 2, 160), through: 65, by: -1) {
                let c = chars[i]
                let next = chars[i + 1]
                if (c == "," || c == ";" || c == ":" || c == "—"), next == " " {
                    return text.index(text.startIndex, offsetBy: i + 2)
                }
            }
        }
        return nil
    }

    private func trailingWord(in chars: [Character], endingBefore index: Int) -> String {
        var j = index - 1
        while j >= 0, chars[j].isLetter { j -= 1 }
        return String(chars[(j + 1)..<index])
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e", "i", "u", "a", "p", "m",
    ]

    static func sanitizeForSpeech(_ raw: String) -> String {
        var text = raw
        // Markdown links [label](url) -> label
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // Bare URLs
        text = text.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        // Markdown formatting symbols
        text = text.replacingOccurrences(of: #"[*_`#~]+"#, with: "", options: .regularExpression)
        // Leading list bullets
        text = text.replacingOccurrences(of: #"(?m)^\s*[-•+]\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Brain Protocol & Events

enum DuplexVoiceBrainEvent: Equatable, Sendable {
    case delta(String)
    case toolActivity(String)
    case finished
    case cancelled
    case failed(String)
}

protocol DuplexVoiceBrain: AnyObject, Sendable {
    var modelLabel: String { get }
    func warmUp()
    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    )
    func summarizeDelegation(
        prompt: String,
        ok: Bool,
        spoken: String,
        summary: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    )
    func abortCurrentTurn()
    func stop()
}

// MARK: - Persistent Warm Fast Copilot Voice Brain

/// Keeps a warm persistent GitHub Copilot SDK session running on Cantrip's `.fast` model tier
/// (`claude-haiku-5.5` low effort by default) with fast read-only MCPs enabled and write/coding
/// tasks delegated cleanly to the main Cantrip Home / Familiar Copilot session.
final class CopilotDuplexVoiceBrain: DuplexVoiceBrain, @unchecked Sendable {
    struct Configuration: Sendable {
        var copilotCommand: String
        var workdir: String
        var model: String
        var effort: String
        var delegationKind: String
        var systemPrompt: String
    }

    private let config: Configuration
    private let queue = DispatchQueue(label: "com.cantrip.duplex-brain")
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var readBuffer = Data()
    private var stopped = false
    private var warmed = false
    private var activeTurnID: String?
    private var activeCallback: (@Sendable (DuplexVoiceBrainEvent) -> Void)?

    var modelLabel: String {
        let short = config.model
            .replacingOccurrences(of: "claude-", with: "")
            .replacingOccurrences(of: "-fast", with: "")
        return short.isEmpty ? "Copilot Voice" : "Copilot · \(short)"
    }

    @MainActor
    static func makeDefault(delegationKind: String) -> CopilotDuplexVoiceBrain {
        let settings = AppSettings.shared
        let resolved = settings.resolveTier(.fast, on: .copilot)
        let model = resolved.model.isEmpty ? "claude-haiku-5.5" : resolved.model
        let effort = resolved.effort.isEmpty ? "low" : resolved.effort
        let command = ToolLocator.shared.copilotCommand(configured: settings.copilotPath)
        let workdir = FileManager.default.homeDirectoryForCurrentUser.path
        let prompt = buildSystemPrompt(delegationKind: delegationKind)
        return CopilotDuplexVoiceBrain(
            config: Configuration(
                copilotCommand: command,
                workdir: workdir,
                model: model,
                effort: effort,
                delegationKind: delegationKind,
                systemPrompt: prompt
            )
        )
    }

    init(config: Configuration) {
        self.config = config
    }

    deinit {
        // Never enqueue async work capturing `self` from `deinit` (object resurrection -> SIGABRT).
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdinHandle?.closeFile()
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
    }

    func warmUp() {
        queue.async { [self] in
            guard !stopped, !warmed else { return }
            do {
                try ensureProcessLocked()
                try sendBridgeCommandLocked([
                    "kind": "warm",
                    "config": bridgeConfigJSON(),
                ])
                warmed = true
            } catch {
                Log.write("duplex-brain: warmUp failed: \(error.localizedDescription)")
            }
        }
    }

    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        sendTurn(prompt: utterance, onEvent: onEvent)
    }

    func summarizeDelegation(
        prompt: String,
        ok: Bool,
        spoken: String,
        summary: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        let status = ok ? "completed" : "failed"
        let detail = summary.isEmpty ? spoken : summary
        let wrapped = """
        [Background update from main Copilot — status: \(status)]
        Original task: \(prompt)
        Result: \(String(detail.prefix(1500)))

        Report this update to the user in 1 to 3 natural, concise spoken sentences. Skip markdown, code, and raw tables—if there are rich details or code, briefly mention they are waiting in chat. Do not emit a DELEGATE tag.
        """
        sendTurn(prompt: wrapped, onEvent: onEvent)
    }

    func abortCurrentTurn() {
        queue.async { [self] in
            guard let turnID = activeTurnID else { return }
            let cb = activeCallback
            activeTurnID = nil
            activeCallback = nil
            cb?(.cancelled)
            _ = try? sendBridgeCommandLocked(["kind": "abort", "turnID": turnID])
        }
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            let cb = activeCallback
            activeTurnID = nil
            activeCallback = nil
            cb?(.cancelled)
            _ = try? sendBridgeCommandLocked(["kind": "stop"])
            stdoutHandle?.readabilityHandler = nil
            stdoutHandle = nil
            stderrHandle?.readabilityHandler = nil
            stderrHandle = nil
            stdinHandle?.closeFile()
            stdinHandle = nil
            if let proc = process {
                if proc.isRunning { proc.terminate() }
                process = nil
            }
        }
    }

    // MARK: - Private Bridge Management

    private func sendTurn(prompt: String, onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
        queue.async { [self] in
            guard !stopped else {
                onEvent(.cancelled)
                return
            }
            if let prevID = activeTurnID {
                let prevCB = activeCallback
                activeTurnID = nil
                activeCallback = nil
                prevCB?(.cancelled)
                _ = try? sendBridgeCommandLocked(["kind": "abort", "turnID": prevID])
            }
            let turnID = UUID().uuidString
            activeTurnID = turnID
            activeCallback = onEvent
            do {
                try ensureProcessLocked()
                try sendBridgeCommandLocked([
                    "kind": "turn",
                    "turnID": turnID,
                    "config": bridgeConfigJSON(),
                    "prompt": prompt,
                ])
                warmed = true
            } catch {
                activeTurnID = nil
                activeCallback = nil
                onEvent(.failed("Voice brain failed to start: \(error.localizedDescription)"))
            }
        }
    }

    private func bridgeConfigJSON() -> [String: Any] {
        [
            "command": config.copilotCommand,
            "workdir": config.workdir,
            "model": config.model,
            "effort": config.effort,
            "systemPrompt": config.systemPrompt,
            "disabledMcpServers": Self.disabledMCPServers,
            "excludedTools": Self.excludedTools,
        ]
    }

    private func ensureProcessLocked() throws {
        if let proc = process, proc.isRunning { return }
        guard let node = ToolLocator.shared.path(for: "node") else {
            throw NSError(domain: "CopilotDuplexVoiceBrain", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Node.js runtime not found for Copilot voice brain.",
            ])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: node)
        proc.arguments = ["--input-type=module", "-e", Self.bridgeScript]
        proc.currentDirectoryURL = URL(fileURLWithPath: config.workdir)
        proc.environment = ToolPath.environment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.queue.async { [weak self] in
                self?.consumeStdoutLocked(chunk)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                Log.write("duplex-brain stderr: \(String(text.prefix(400)))")
            }
        }
        proc.terminationHandler = { [weak self] terminated in
            self?.queue.async { [weak self] in
                guard let self, self.process === terminated else { return }
                self.process = nil
                self.stdinHandle = nil
                self.stdoutHandle?.readabilityHandler = nil
                self.stdoutHandle = nil
                self.stderrHandle?.readabilityHandler = nil
                self.stderrHandle = nil
                self.warmed = false
                if let cb = self.activeCallback {
                    self.activeTurnID = nil
                    self.activeCallback = nil
                    cb(.failed("Voice brain runtime exited unexpectedly."))
                }
            }
        }

        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stderrHandle = errPipe.fileHandleForReading
    }

    private func sendBridgeCommandLocked(_ obj: [String: Any]) throws {
        guard let stdinHandle else {
            throw NSError(domain: "CopilotDuplexVoiceBrain", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Voice brain stdin unavailable.",
            ])
        }
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
    }

    private func consumeStdoutLocked(_ chunk: Data) {
        readBuffer.append(chunk)
        while let newline = readBuffer.firstIndex(of: 0x0A) {
            let line = Data(readBuffer[..<newline])
            readBuffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let kind = obj["kind"] as? String else { continue }
            handleBridgeMessageLocked(kind: kind, obj: obj)
        }
    }

    private func handleBridgeMessageLocked(kind: String, obj: [String: Any]) {
        if kind == "ready" {
            let ms = obj["ms"] as? Int ?? 0
            Log.write("duplex-brain: warm Copilot session ready (\(config.model), \(ms)ms)")
            return
        }
        if kind == "log", let msg = obj["message"] as? String {
            Log.write("duplex-brain: \(msg)")
            return
        }
        guard let turnID = obj["turnID"] as? String, turnID == activeTurnID,
              let cb = activeCallback else { return }

        switch kind {
        case "delta":
            if let text = obj["text"] as? String, !text.isEmpty {
                cb(.delta(text))
            }
        case "tool":
            if let name = obj["name"] as? String {
                cb(.toolActivity(Self.friendlyToolLabel(name)))
            }
        case "done":
            activeTurnID = nil
            activeCallback = nil
            cb(.finished)
        case "cancelled":
            activeTurnID = nil
            activeCallback = nil
            cb(.cancelled)
        case "error":
            activeTurnID = nil
            activeCallback = nil
            cb(.failed((obj["message"] as? String) ?? "Voice brain error."))
        default:
            break
        }
    }

    static func friendlyToolLabel(_ rawName: String) -> String {
        let lower = rawName.lowercased()
        if lower.contains("calendar") || lower.contains("trip_calendar") { return "Checking your calendar…" }
        if lower.contains("flight") || lower.contains("kiwi") { return "Checking flights…" }
        if lower.contains("mail") { return "Checking email…" }
        if lower.contains("message") { return "Checking messages…" }
        if lower.contains("contact") { return "Looking up contacts…" }
        if lower.contains("firefly") || lower.contains("expense") { return "Checking finances…" }
        if lower.contains("ha_") || lower.contains("homelab") { return "Checking your smart home…" }
        if lower.contains("paperless") { return "Searching documents…" }
        if lower.contains("spotify") { return "Checking Spotify…" }
        if lower.contains("web_search") || lower.contains("web_fetch") { return "Searching the web…" }
        return "Looking that up…"
    }

    static func buildSystemPrompt(delegationKind: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d, yyyy h:mm a zzz"
        let nowText = formatter.string(from: Date())
        let assistantName = delegationKind == "familiar" ? "Familiar" : "Cantrip"
        let mainName = delegationKind == "familiar" ? "Familiar's main Copilot agent" : "Cantrip Home's main Copilot agent"

        return """
        You are \(assistantName) Voice, a fast, intelligent spoken voice front-end (current time: \(nowText)).

        Conversation style:
        - Speak like a sharp, warm, concise colleague in a live voice call—similar to ChatGPT or Claude Voice Mode.
        - Keep replies natural and brief: usually 1 to 3 crisp spoken sentences unless the user explicitly asks for a longer walkthrough.
        - Never output Markdown formatting, bullet points, numbered lists, code blocks, emojis, or raw URLs. Everything you write is read aloud verbatim by TTS.

        Direct fast tools vs. delegating to \(mainName):
        - Use your built-in fast read-only tools directly for quick lookups: calendar, flights, mail/messages search, contacts, smart-home status, personal finances, documents, music status, and web search.
        - Delegate to \(mainName) whenever the user asks for:
          1. Any write or state-changing action (controlling smart-home devices/scenes, music playback or playlist edits, sending messages, scheduling tasks, git/deploy/publishing).
          2. Coding, debugging, reading/editing repositories, running commands, or checking builds/CI.
          3. Deep multi-step research, detailed financial/system breakdowns, or creating/editing interactive Spaces.
        - When delegating, speak ONE brief, natural acknowledgment sentence right away (e.g. "On it, I'm having Copilot look into that now—feel free to keep talking while it works.") and put this directive at the very end of your reply:
          [[DELEGATE: <clear, self-contained request with full context for main Copilot>]]
        - Never mention the bracket syntax aloud. Only delegate when the request genuinely needs actions, code, or deep work—handle normal conversation and quick lookups yourself right away.
        """
    }

    // Fast read-only MCPs stay enabled (`homelab`, `personal`, `spotify` read-only, `kiwi`).
    // Heavy / write / dev MCPs are disabled to keep prompt cache lean and startup fast.
    static let disabledMCPServers: [String] = [
        "agent_chrome", "bitwarden", "cantrip_code", "forms", "mobbin", "n8n",
        "notion", "rea", "revenuecat", "seats_aero", "sentry", "supabase", "xcode",
    ]

    static let excludedTools: [String] = [
        "bash", "read_bash", "stop_bash", "list_bash",
        "create", "edit", "view", "grep", "glob",
        "sql", "task", "read_agent", "write_agent", "list_agents",
        "ask_user", "run_dynamic_workflow", "dynamic_workflows_manage",
        "semantic_code_search", "lexical_code_search", "skill",
        // Spotify mutations stay gated in main Copilot (phone approval policy)
        "spotify-spotify_add_tracks", "spotify-spotify_create_playlist",
        "spotify-spotify_dedupe_playlist", "spotify-spotify_playback",
        "spotify-spotify_remove_from_library", "spotify-spotify_remove_tracks",
        "spotify-spotify_restore_playlist", "spotify-spotify_save",
        "spotify-spotify_update_playlist",
    ]

    static let bridgeScript = CopilotRuntime.discoveryScript + "\n" + CopilotRuntime.sdkScript + "\n" + #"""
    import { createInterface } from 'node:readline';

    let client = null, session = null, stopping = false;
    let activeTurnID = null;
    let turnSawEvent = false;
    let turnIdleResolve = null;
    let pendingAbort = Promise.resolve();
    let commands = Promise.resolve();

    const emit = msg => process.stdout.write(JSON.stringify(msg) + '\n');
    const errorText = err => String(err?.message ?? err).slice(0, 1000);

    const allowedReadMCPServers = new Set(['homelab', 'personal', 'kiwi', 'spotify']);
    const blockedSpotifyTools = new Set([
      'spotify_add_tracks', 'spotify_create_playlist', 'spotify_dedupe_playlist',
      'spotify_playback', 'spotify_remove_from_library', 'spotify_remove_tracks',
      'spotify_restore_playlist', 'spotify_save', 'spotify_update_playlist'
    ]);

    function isAllowedVoicePermission(request) {
      const kind = String(request?.kind ?? '').toLowerCase();
      if (kind === 'read' || kind === 'web_search' || kind === 'web_fetch' || kind === 'url') return true;
      const server = String(request?.serverName ?? '').toLowerCase();
      const tool = String(request?.toolName ?? '').toLowerCase();
      if (allowedReadMCPServers.has(server)) {
        if (server === 'spotify' && blockedSpotifyTools.has(tool)) return false;
        return request?.readOnly !== false || server === 'homelab' || server === 'personal' || server === 'kiwi';
      }
      if (request?.readOnly === true && kind === 'mcp') return true;
      return false;
    }

    function onEvent(event) {
      if (stopping || !activeTurnID || event.agentId) return;
      const turnID = activeTurnID;
      if (event.type === 'user.message' || event.type === 'assistant.turn_start' || event.type === 'assistant.message_start') {
        turnSawEvent = true;
      } else if (event.type === 'assistant.message_delta') {
        turnSawEvent = true;
        const text = event.data?.deltaContent ?? '';
        if (text) emit({ kind: 'delta', turnID, text });
      } else if (event.type === 'tool.execution_start') {
        turnSawEvent = true;
        const name = String(event.data?.toolName ?? '');
        if (name) emit({ kind: 'tool', turnID, name });
      } else if (event.type === 'session.error') {
        const msg = event.data?.message ?? 'Copilot session error.';
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        emit({ kind: 'error', turnID, message: String(msg) });
      } else if (event.type === 'session.idle') {
        if (!turnSawEvent) return;
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        emit({ kind: 'done', turnID });
      }
    }

    async function ensureSession(config) {
      if (session) return;
      const t0 = Date.now();
      const paths = resolveCopilotRuntime(config.command);
      const sdk = await import(paths.sdk);
      client = createCopilotClient(sdk, paths, config.workdir);
      await client.start();
      const options = copilotSessionOptions(sdk, {
        clientName: 'CantripVoice',
        workingDirectory: config.workdir,
        model: config.model || undefined,
        reasoningEffort: config.effort || 'low',
        streaming: true,
        remoteSession: 'off',
        mcpOAuthTokenStorage: 'persistent',
        memory: { enabled: false },
        enableMcpApps: false,
        excludedTools: config.excludedTools ?? [],
        disabledMcpServers: config.disabledMcpServers ?? [],
        toolSearch: { enabled: false },
        systemMessage: { mode: 'replace', content: String(config.systemPrompt ?? '') },
        includeSubAgentStreamingEvents: false,
        enableFileHooks: false,
        onPermissionRequest: async request => {
          if (isAllowedVoicePermission(request)) return { kind: 'approve-once' };
          return {
            kind: 'reject',
            feedback: 'Cantrip Voice front-end is read-only. Delegate this action to main Copilot using [[DELEGATE: ...]].'
          };
        },
        onEvent
      });
      session = await client.createSession(options);
      // Wait briefly for the 4 fast MCP servers so the first tool call never races startup.
      const deadline = Date.now() + 4000;
      while (Date.now() < deadline && !stopping) {
        try {
          const servers = (await session.rpc?.mcp?.list?.())?.servers ?? [];
          if (!servers.some(s => s.status === 'pending')) break;
        } catch { break; }
        await new Promise(r => setTimeout(r, 80));
      }
      emit({ kind: 'ready', ms: Date.now() - t0 });
    }

    async function handleCommand(cmd) {
      if (stopping) return;
      if (cmd.kind === 'warm') {
        await ensureSession(cmd.config);
      } else if (cmd.kind === 'turn') {
        await pendingAbort;
        await ensureSession(cmd.config);
        activeTurnID = cmd.turnID;
        turnSawEvent = false;
        const done = new Promise(resolve => { turnIdleResolve = resolve; });
        try {
          await session.send({ prompt: String(cmd.prompt ?? ''), mode: 'enqueue' });
          await done;
        } catch (err) {
          if (activeTurnID === cmd.turnID) {
            activeTurnID = null;
            turnSawEvent = false;
            turnIdleResolve = null;
            emit({ kind: 'error', turnID: cmd.turnID, message: errorText(err) });
          }
        }
      } else if (cmd.kind === 'stop') {
        stopping = true;
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        try { await session?.abort?.(); } catch {}
        try { await client?.stop?.(); } catch {}
        process.exit(0);
      }
    }

    const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
    rl.on('line', line => {
      if (!line.trim()) return;
      let cmd;
      try { cmd = JSON.parse(line); } catch { return; }
      if (cmd.kind === 'abort') {
        // Handle abort immediately (do NOT wait behind an in-flight turn in the command chain).
        if (activeTurnID && (!cmd.turnID || activeTurnID === cmd.turnID)) {
          const cancelledID = activeTurnID;
          activeTurnID = null;
          turnSawEvent = false;
          if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
          emit({ kind: 'cancelled', turnID: cancelledID });
          pendingAbort = Promise.resolve(session?.abort?.())
            .catch(() => {})
            .then(() => new Promise(r => setTimeout(r, 30)));
        }
        return;
      }
      commands = commands.then(() => handleCommand(cmd)).catch(err => {
        emit({ kind: 'log', message: 'command error: ' + errorText(err) });
        if (cmd.turnID) emit({ kind: 'error', turnID: cmd.turnID, message: errorText(err) });
      });
    });
    rl.on('close', async () => {
      stopping = true;
      try { await client?.stop?.(); } catch {}
      process.exit(0);
    });
    """#
}
