import Foundation

/// Only for final tool replies, never intermediate data consumed by other tools.
enum ModelToolResult {
    static let preference = "reduceModelToolResults"
    static let statusTools: Set<String> = ["crazygame_status", "homelab_ops_status"]

    static func allowsPreview(_ query: String) -> Bool {
        !ConversationContextBuilder.explicitlyRequestsFullHistory(query) &&
            query.range(of: #"\b(all|each|every|everything|entire|whole|exact|exactly|full|verbatim|quote|literal|raw|original|json|csv|yaml|xml|schema|complete|unfiltered|unabridged|uncompressed|unmodified|untruncated)\b"#,
                        options: [.regularExpression, .caseInsensitive]) == nil
    }

    private static let constraint = try! NSRegularExpression(
        pattern: #"(?i)\b(confirm\w*|approv\w*|consent|authori[sz]\w*|must|never|do not|don['’]t|cannot|stop until|ask (?:me|first)|no (?:writes?|changes?|publishing|deploy\w*|uploads?)|read.only|requires? (?:owner|user)|done when)\b"#)

    static func hasConstraint(_ text: String) -> Bool {
        constraint.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // An ambiguous or failed result is more important than the preview budget.
    private static let diagnostic = try! NSRegularExpression(
        pattern: #"(?i)\b(error|fail(?:ed|ure)?|fatal|panic|exception|warning|denied|forbidden|unauthorized|permission|security|unsafe|blocked|refused|reject(?:ed)?|invalid|timeout|expired|stale|unhealthy|degraded|offline|crash|critical|violation|vulnerab\w*|cancelled|approval|sandbox|quarantine|unverified|incomplete|not found|timed out|not permitted)\b"#)

    private static let evidence = try! NSRegularExpression(
        pattern: #"(?i)(?:\b|_)(verified|baseline|benchmark|fps|deadline|monitoring|pending|partial|truncated|conflicting|superseded|completion)(?:\b|_)"#)

    static func hasEvidence(_ text: String) -> Bool {
        evidence.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func important(_ text: String) -> Bool {
        diagnostic.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil || hasEvidence(text)
    }

    /// Drop routine rows only. Keep parent identifiers, timestamps, counts, pagination and
    /// unfamiliar fields; never manufacture a successful state from a partial response.
    private static func projection(_ object: Any, depth: Int = 0) -> Any {
        guard depth < 8 else { return object }
        if let dict = object as? [String: Any] {
            if dict["stale"] as? Bool == true || dict["partial"] as? Bool == true ||
                dict["truncated"] as? Bool == true || dict["hasMore"] as? Bool == true ||
                dict["complete"] as? Bool == false || dict["conflicts"] != nil {
                return object
            }
            return dict.mapValues { projection($0, depth: depth + 1) }
        }
        guard let rows = object as? [[String: Any]], rows.count > 6 else { return object }
        // Repeated identities may represent conflicting snapshots or a state transition.
        var seen: [String: [String: Any]] = [:]
        for row in rows {
            guard let key = (row["id"] ?? row["name"]) as? String else { continue }
            if let previous = seen[key], !(previous as NSDictionary).isEqual(to: row) { return rows }
            seen[key] = row
        }
        var skipped = 0
        let kept = rows.enumerated().compactMap { index, row -> [String: Any]? in
            guard index >= 2, index < rows.count - 2,
                  (row["status"] == nil) != (row["state"] == nil),
                  let state = (row["status"] ?? row["state"]) as? String,
                  ["ok", "healthy", "passed", "success", "completed"].contains(state.lowercased()),
                  row.keys.allSatisfy({ ["id", "name", "status", "state", "duration", "time", "timestamp",
                                          "startedAt", "finishedAt", "updatedAt", "version", "path"].contains($0) }),
                  row.values.allSatisfy({ value in
                      if let string = value as? String { return !important(string) && !hasConstraint(string) }
                      return value is NSNumber
                  })
            else { return row }
            skipped += 1
            return nil
        }
        guard skipped > 0 else { return rows }
        return ["preview": kept, "omittedRoutineRows": skipped, "totalRows": rows.count] as [String: Any]
    }

    private static func preview(_ text: String, body: String, source: String, directory: URL) -> String? {
        let bytes = text.utf8.count
        guard body.utf8.count + 512 < bytes,
              SecretRedaction.redact(text) == text, TestOutputCompactor.redactSecrets(text) == text else { return nil }
        guard let path = ToolOutputPruner.writeSpillFile(text, toolName: source, callID: nil, directory: directory) else {
            Log.write("tool preview: full output unavailable; retaining the original result")
            return nil
        }
        let pointer = (path as NSString).abbreviatingWithTildeInPath
        return "[Cantrip \(source) preview; truncated from \(bytes) bytes. Recover omitted evidence before relying on it; refresh stale or conflicting results. Full result: \(pointer)]\n" + body
    }

    static func statusReply(_ message: Data, tool: String, directory: URL = ToolOutputPruner.spillDirectory) -> Data {
        guard statusTools.contains(tool), message.count > 2_048, message.count <= 2_000_000,
              var envelope = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              envelope["error"] == nil, envelope["method"] == nil,
              var result = envelope["result"] as? [String: Any], result["structuredContent"] == nil,
              result["isError"] == nil || result["isError"] as? Bool == false,
              var parts = result["content"] as? [[String: Any]], parts.count == 1,
              parts[0]["type"] as? String == "text", let text = parts[0]["text"] as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: projection(object), options: [.sortedKeys, .withoutEscapingSlashes]),
              let reduced = preview(text, body: String(decoding: data, as: UTF8.self),
                                    source: "homelab/\(tool)", directory: directory) else { return message }
        parts[0]["text"] = reduced
        result["content"] = parts
        envelope["result"] = result
        do { return try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes]) }
        catch {
            Log.write("tool preview: could not encode MCP reply; retaining the original result")
            return message
        }
    }

    static func shell(_ text: String, command: String, exit: Int32, query: String,
                      directory: URL = ToolOutputPruner.spillDirectory) -> String {
        let status = "[run_shell exit \(exit)]\n"
        guard text.utf8.count > 2_048, !hasConstraint(text), allowsPreview(query) else { return status + text }
        let lines = text.components(separatedBy: "\n")
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        let isTest = TestOutputCompactor.isTestRunnerCommand(cmd)
        if isTest ||
            cmd.range(of: #"^(swift build|xcodebuild|make|cargo build|npm run build)\b"#, options: .regularExpression) != nil {
            // Remove only known progress noise. Multi-line errors (including unlabelled
            // details, source and carets) aren't reliably recoverable from a head/tail cut.
            let meaningful = lines.filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Test Case '") && (trimmed.hasSuffix("started.") || trimmed.contains("' passed (")) {
                    return important(trimmed)
                }
                if trimmed.hasPrefix("Compiling ") || trimmed.hasPrefix("CompileSwift ") ||
                    trimmed.range(of: #"^\[\d+/\d+\] (Compiling|Linking|Emitting module) "#, options: .regularExpression) != nil {
                    return important(trimmed)
                }
                return true
            }
            let counts: String
            if isTest {
                let stats = TestOutputCompactor.compact(output: text, command: cmd, exitCode: exit, saveRawLog: false)
                counts = [stats.passedCount.map { "\($0) passed" }, stats.failedCount.map { "\($0) failed" },
                          stats.skippedCount.map { "\($0) skipped" }].compactMap { $0 }.joined(separator: ", ")
            } else {
                counts = ""
            }
            body = "[Build/test: \(lines.count - meaningful.count) progress lines omitted] \(counts)\n"
                + meaningful.joined(separator: "\n")
        } else if exit == 0, cmd.range(of: #"^(rg|grep|git grep)\s"#, options: .regularExpression) != nil {
            let terms = Set(HomeFTS5Retrieval.filteredTerms(query: query).map(\.word))
            var ranked: [(index: Int, line: String, required: Bool, score: Int)] = []
            for (index, line) in lines.enumerated() {
                let score = terms.intersection(ConversationContextBuilder.words(in: line)).count
                ranked.append((index, line, important(line), score))
            }
            ranked.sort { a, b in a.score != b.score ? a.score > b.score : a.index < b.index }
            var remaining = 2_800
            let selected = ranked.filter { row in
                guard row.required || row.line.utf8.count <= remaining else { return false }
                remaining -= row.line.utf8.count + 1
                return true
            }
            body = "[Search: \(selected.count) of \(lines.count) lines, ranked by relevance]\n"
                + selected.map { $0.line }.joined(separator: "\n")
        } else if exit == 0, !important(text) {
            body = ToolOutputPruner.utf8Prefix(text, maxBytes: 1_600) + "\n…\n"
                + ToolOutputPruner.utf8Suffix(text, maxBytes: 700)
        } else {
            return status + text
        }
        return status + (preview(text, body: body, source: "run_shell", directory: directory) ?? text)
    }
}
