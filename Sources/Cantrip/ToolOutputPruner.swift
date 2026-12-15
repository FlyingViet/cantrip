import Foundation

/// Prunes and compacts stale large tool outputs (`> 4 KB` older than the latest `3` turns) into
/// compact summaries with deterministic pointers across every host-managed history, replay, recap,
/// and MCP response layer.
///
/// Upstream CLI wire-history boundary:
/// While a Copilot CLI, Claude Code, or Codex CLI runtime process is alive in memory, the CLI
/// itself owns its live in-RAM conversation wire history between turns. Cantrip controls:
/// 1. Pre-resume compaction of Copilot `events.jsonl` (`CopilotSessionHistory.compactStaleToolOutputs`),
/// 2. Live multi-turn and multi-step tool histories in `OpenAICompatibleBackend` and `PrivateLocalBackend`,
/// 3. Stateless replay & recap builders (`ConversationContextBuilder`, `HomeLocalProfile`), and
/// 4. Safe active-turn spill guardrails on oversized MCP / shell tool outputs (`HomeLazyMCPHost`,
///    `OpenAICompatibleBackend`, `PrivateLocalBackend`).
enum ToolOutputPruner {
    /// Outputs strictly larger than 4 KB become eligible for compaction once stale.
    static let staleByteThreshold = 4_096
    /// Tool outputs within the latest 3 turns / tool rounds stay intact.
    static let activeTurnWindow = 3
    /// Safe active-turn guardrail cap before spilling giant raw tool dumps to a disposable file.
    static let activeGuardrailSoftBytes = 48_000
    /// Stable prefix marking already-compacted outputs so pruning is strictly idempotent.
    static let compactedPrefix = "[Compacted stale tool output:"
    private static let previewCharacterLimit = 180

    struct PruneResult: Equatable, Sendable {
        var compactedCount = 0
        var bytesSaved = 0
    }

    struct ActiveGuardrailResult: Equatable, Sendable {
        let text: String
        let spilledPath: String?
        let savedBytes: Int
    }

    /// Disposable cache directory under `~/.cache/Cantrip/tmp/tool-outputs` (covered by
    /// `StorageUpkeep.disposableCacheSubdirectories` `"tmp"` for automatic TTL pruning).
    static var spillDirectory: URL {
        CantripPaths.cache("tmp/tool-outputs", isDirectory: true)
    }

    static func isAlreadyCompacted(_ text: String) -> Bool {
        text.hasPrefix(compactedPrefix)
    }

    /// Operate on the outgoing copy after fitting, never on saved history. Re-read the source
    /// on every call; only identical read results in this very request may be shared.
    static func foldRepeatedReads(_ messages: inout [[String: Any]], successful: Set<String>? = nil) -> Int {
        var calls: [String: String] = [:]
        var latest: [String: (content: String, id: String)] = [:]
        var seen = Set<String>()
        var saved = 0
        for i in messages.indices {
            if messages[i]["role"] as? String == "user" {
                calls.removeAll(keepingCapacity: true)
                latest.removeAll(keepingCapacity: true)
            }
            if let entries = messages[i]["tool_calls"] as? [[String: Any]] {
                for entry in entries {
                    guard let id = entry["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
                          seen.insert(id).inserted,
                          id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                          let fn = entry["function"] as? [String: Any],
                          let name = fn["name"] as? String, let args = fn["arguments"] as? String else {
                        calls.removeAll(keepingCapacity: true)
                        latest.removeAll(keepingCapacity: true)
                        continue
                    }
                    let tool = name.components(separatedBy: "__").last ?? name
                    let shellRead = tool == "run_shell" && successful?.contains(id) == true
                        && isFileRead(arguments: args)
                    if (["view", "read", "read_file", "readFile"].contains(tool) || shellRead),
                       successful?.contains(id) != false {
                        calls[id] = name + "\n" + args
                    } else {
                        calls.removeAll(keepingCapacity: true)
                        latest.removeAll(keepingCapacity: true)
                    }
                }
            }
            guard messages[i]["role"] as? String == "tool", let id = messages[i]["tool_call_id"] as? String,
                  let key = calls.removeValue(forKey: id), let content = messages[i]["content"] as? String else { continue }
            if let prior = latest[key], content.utf8.count > 512,
               content.utf8.elementsEqual(prior.content.utf8), !isAlreadyCompacted(content) {
                let note = "[Read result identical to tool_call_id=\(prior.id) above.]"
                guard note.utf8.count < content.utf8.count else { continue }
                messages[i]["content"] = note
                saved += content.utf8.count - note.utf8.count
            } else {
                latest[key] = (content, id)
            }
        }
        return saved
    }

    static func isFileRead(arguments: String) -> Bool {
        guard let parsed = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
              let command = parsed["command"] as? String else { return false }
        return command.range(of: #"^(cat|head|tail) (?:-- )?[a-zA-Z0-9_./][a-zA-Z0-9_./-]*\z"#,
                             options: .regularExpression) != nil
    }

    /// Collapses a stale tool output (`> thresholdBytes`) into a compact summary + pointer.
    /// Returns `text` unchanged when at or below `thresholdBytes` or already compacted.
    static func compactStaleOutput(
        _ text: String,
        toolName: String? = nil,
        callID: String? = nil,
        turnAge: Int? = nil,
        pointer: String? = nil,
        thresholdBytes: Int = staleByteThreshold,
        persistSpill: Bool = false,
        spillDirectory: URL? = nil
    ) -> String {
        guard !isAlreadyCompacted(text), text.utf8.count > thresholdBytes else {
            return text
        }
        let originalBytes = text.utf8.count
        let lineCount = text.reduce(into: 1) { count, ch in
            if ch == "\n" { count += 1 }
        }
        let label = normalizedToolLabel(toolName)
        let sizeText = formatByteSize(originalBytes)
        let ageText = turnAge.map { " · \($0) turns ago" } ?? " · >\(activeTurnWindow) turns ago"
        let jsonShape = summarizeJSONStructure(text)
        let jsonNote = jsonShape.map { " · \($0)" } ?? ""
        let preview = compactPreview(SecretRedaction.redact(text))

        var resolvedPointer = pointer
        if resolvedPointer == nil && persistSpill {
            resolvedPointer = writeSpillFile(
                text,
                toolName: toolName,
                callID: callID,
                directory: spillDirectory ?? Self.spillDirectory
            )
        }
        let pointerText: String
        if let resolvedPointer, !resolvedPointer.isEmpty {
            pointerText = resolvedPointer
        } else if let callID, !callID.isEmpty {
            pointerText = "call_id=\(callID) (re-run \(label) if full output is needed)"
        } else {
            pointerText = "re-run \(label) if full output is needed"
        }

        return "\(compactedPrefix) \(label) · \(sizeText) (\(lineCount) lines)\(ageText)\(jsonNote) · preview: \"\(preview)\" · pointer: \(pointerText)]"
    }

    /// Applies a safe active-turn size guardrail to a giant raw tool output: when `text` exceeds
    /// `maxBytes`, spills the full payload to a 0600 temp file under `~/.cache/Cantrip/tmp/tool-outputs`
    /// and returns a bounded head + tail excerpt plus the spill file pointer.
    static func guardrailActiveOutput(
        _ text: String,
        toolName: String,
        maxBytes: Int = activeGuardrailSoftBytes,
        spillDirectory: URL? = nil
    ) -> ActiveGuardrailResult {
        let originalBytes = text.utf8.count
        guard maxBytes >= 1_024, originalBytes > maxBytes else {
            return ActiveGuardrailResult(text: text, spilledPath: nil, savedBytes: 0)
        }
        let spilled = writeSpillFile(
            text,
            toolName: toolName,
            callID: nil,
            directory: spillDirectory ?? Self.spillDirectory
        )
        let pointerNote = spilled.map { " Full output saved at: \($0)" }
            ?? " Re-run with tighter filters or pagination to inspect the omitted middle."
        let notice = "\n\n[Cantrip tool-output guardrail: \(normalizedToolLabel(toolName)) returned \(formatByteSize(originalBytes)); truncated to stay within \(formatByteSize(maxBytes)).\(pointerNote)]\n\n"
        let budget = max(256, maxBytes - notice.utf8.count)
        let headBudget = (budget * 65) / 100
        let tailBudget = max(0, budget - headBudget)
        let head = utf8Prefix(text, maxBytes: headBudget)
        let tail = tailBudget > 0 ? utf8Suffix(text, maxBytes: tailBudget) : ""
        let compacted = head + notice + tail
        let saved = max(0, originalBytes - compacted.utf8.count)
        return ActiveGuardrailResult(text: compacted, spilledPath: spilled, savedBytes: saved)
    }

    /// Prunes stale large `"role": "tool"` messages (`> thresholdBytes` older than `keepRecentTurns`
    /// user turns) inside OpenAI-style chat `history` arrays (`OpenAICompatibleBackend`,
    /// `PrivateLocalBackend`), keeping all active-turn tool outputs (even across multi-step tool
    /// loops) and the latest `keepRecentTurns` turns 100% intact.
    @discardableResult
    static func pruneOpenAIMessages(
        _ history: inout [[String: Any]],
        keepRecentTurns: Int = activeTurnWindow,
        thresholdBytes: Int = staleByteThreshold,
        persistSpill: Bool = false,
        spillDirectory: URL? = nil
    ) -> PruneResult {
        guard !history.isEmpty else { return PruneResult() }
        let keep = max(1, keepRecentTurns)

        // Map tool_call_id -> function name and track user-turn epochs so active-turn tool calls
        // remain 100% intact while stale (>3 user turns old) >4 KB tool outputs compact cleanly.
        var toolNamesByCallID: [String: String] = [:]
        var userEpoch = 0
        var seenUser = false
        var messageUserEpochs: [Int] = []
        messageUserEpochs.reserveCapacity(history.count)

        for message in history {
            let role = message["role"] as? String ?? ""
            if role == "user" {
                if seenUser { userEpoch += 1 }
                seenUser = true
            } else if role == "assistant",
                      let toolCalls = message["tool_calls"] as? [[String: Any]],
                      !toolCalls.isEmpty {
                for call in toolCalls {
                    if let id = call["id"] as? String, !id.isEmpty,
                       let fn = call["function"] as? [String: Any],
                       let name = fn["name"] as? String, !name.isEmpty {
                        toolNamesByCallID[id] = name
                    }
                }
            }
            messageUserEpochs.append(userEpoch)
        }
        guard seenUser else { return PruneResult() }

        var result = PruneResult()
        for index in history.indices {
            guard history[index]["role"] as? String == "tool",
                  let content = history[index]["content"] as? String,
                  !isAlreadyCompacted(content),
                  content.utf8.count > thresholdBytes else { continue }

            let userAge = max(0, userEpoch - messageUserEpochs[index])
            guard userAge >= keep else { continue }

            let callID = history[index]["tool_call_id"] as? String
            let toolName = callID.flatMap { toolNamesByCallID[$0] }
            let compacted = compactStaleOutput(
                content,
                toolName: toolName,
                callID: callID,
                turnAge: userAge,
                thresholdBytes: thresholdBytes,
                persistSpill: persistSpill,
                spillDirectory: spillDirectory
            )
            if compacted.utf8.count < content.utf8.count {
                result.compactedCount += 1
                result.bytesSaved += content.utf8.count - compacted.utf8.count
                history[index]["content"] = compacted
            }
        }
        return result
    }

    // MARK: - Helpers

    private static func normalizedToolLabel(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "tool" : trimmed
    }

    static func formatByteSize(_ bytes: Int) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        return String(format: "%.1f KB", Double(bytes) / 1_024.0)
    }

    private static func summarizeJSONStructure(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "{" || first == "[",
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        if let dict = obj as? [String: Any] {
            let keys = dict.keys.sorted().prefix(6).joined(separator: ", ")
            let more = dict.count > 6 ? " +\(dict.count - 6) more" : ""
            return "JSON keys: \(keys)\(more)"
        }
        if let arr = obj as? [Any] {
            return "JSON array (\(arr.count) items)"
        }
        return nil
    }

    private static func compactPreview(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: "\"", with: "'")
        guard collapsed.count > previewCharacterLimit else { return collapsed }
        return String(collapsed.prefix(previewCharacterLimit - 1)) + "…"
    }

    static func writeSpillFile(
        _ text: String,
        toolName: String?,
        callID: String?,
        directory: URL
    ) -> String? {
        let safePrefix = normalizedToolLabel(toolName)
            .map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }
        let stem = String(String(safePrefix).prefix(32))
        let suffix = (callID?.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(12)).map(String.init)
            ?? String(UUID().uuidString.prefix(12))
        let file = directory.appendingPathComponent("\(stem)-\(suffix).txt")
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try PrivateFile.write(Data(text.utf8), to: file)
            return file.path
        } catch {
            return nil
        }
    }

    static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let len = text[end..<next].utf8.count
            if used + len > maxBytes { break }
            used += len
            end = next
        }
        return String(text[..<end])
    }

    static func utf8Suffix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var start = text.endIndex
        while start > text.startIndex {
            let prev = text.index(before: start)
            let len = text[prev..<start].utf8.count
            if used + len > maxBytes { break }
            used += len
            start = prev
        }
        return String(text[start...])
    }
}
