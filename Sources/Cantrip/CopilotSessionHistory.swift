import Foundation

/// The size of a Copilot CLI session's saved history, which decides whether a new runtime resumes it.
///
/// Resuming replays the session's whole event log (`events.jsonl`, including everything before its
/// compactions and every image the agent viewed), and the runtime keeps about 6.5 times the log's
/// size in memory: a 98 MB log resumed into 806 MB, a 254 MB one into 2.2 GB, against 163 MB for a
/// new session (Copilot CLI 1.0.113, 2026-11-19). Past `maximumResumedBytes`, a tab's next runtime
/// starts a new session instead, seeded with the conversation's recap (`initialPrompt`), as when
/// its saved session can't be resumed; the tab and its visible history are unchanged.
enum CopilotSessionHistory {
    /// About 0.5 GB once resumed.
    static let maximumResumedBytes: Int64 = 64 << 20

    /// The CLI's session folder: `$COPILOT_HOME/session-state`, else `~/.copilot/session-state`.
    static func folder(environment: [String: String] = ProcessInfo.processInfo.environment,
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let base = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".copilot")
        return base.appendingPathComponent("session-state", isDirectory: true)
    }

    /// The session's event log size; nil when there's none (or the ID isn't a plain name).
    static func bytes(of sessionID: String, in folder: URL = folder()) -> Int64? {
        guard !sessionID.isEmpty, !sessionID.contains("/"), sessionID != ".", sessionID != ".." else { return nil }
        let log = folder.appendingPathComponent(sessionID).appendingPathComponent("events.jsonl")
        return (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.int64Value
    }

    /// The history's size when it is too large to resume; nil when the session can resume.
    static func tooLargeToResume(_ sessionID: String, in folder: URL = folder(),
                                 limit: Int64 = maximumResumedBytes) -> Int64? {
        guard let size = bytes(of: sessionID, in: folder), size > limit else { return nil }
        return size
    }

    struct EnvelopeStripResult: Equatable {
        var messagesStripped = 0
        var bytesSaved: Int64 = 0
    }

    struct ToolOutputCompactionResult: Equatable {
        var compactedOutputs = 0
        var bytesSaved: Int64 = 0
    }

    /// Compacts stale large tool outputs (`> thresholdBytes` from turns older than the latest
    /// `keepRecentTurns` user turns) inside a Copilot CLI session's `events.jsonl` before resume.
    /// Keeps tool outputs from the latest `keepRecentTurns` turns 100% intact, preserves all event
    /// metadata (`id`, `parentId`, timestamps, `toolCallId`, `success`), skips while any live CLI
    /// holds `inuse.<pid>.lock`, refuses invalid UTF-8, and writes atomically with `fsync` + inode/mtime check.
    @discardableResult
    static func compactStaleToolOutputs(
        sessionID: String,
        in folder: URL = folder(),
        keepRecentTurns: Int = ToolOutputPruner.activeTurnWindow,
        thresholdBytes: Int = ToolOutputPruner.staleByteThreshold,
        dryRun: Bool = false
    ) throws -> ToolOutputCompactionResult {
        guard !sessionID.isEmpty, !sessionID.contains("/"), sessionID != ".", sessionID != ".." else {
            return ToolOutputCompactionResult()
        }
        let log = folder.appendingPathComponent(sessionID).appendingPathComponent("events.jsonl")
        guard FileManager.default.fileExists(atPath: log.path) else { return ToolOutputCompactionResult() }
        return try compactStaleToolOutputs(
            in: log,
            keepRecentTurns: keepRecentTurns,
            thresholdBytes: thresholdBytes,
            dryRun: dryRun
        )
    }

    @discardableResult
    static func compactStaleToolOutputs(
        in file: URL,
        keepRecentTurns: Int = ToolOutputPruner.activeTurnWindow,
        thresholdBytes: Int = ToolOutputPruner.staleByteThreshold,
        dryRun: Bool = false
    ) throws -> ToolOutputCompactionResult {
        let fm = FileManager.default
        let parent = file.deletingLastPathComponent()
        guard !hasLiveRuntimeLock(in: parent) else { return ToolOutputCompactionResult() }

        let attributes = try fm.attributesOfItem(atPath: file.path)
        let raw = try Data(contentsOf: file)
        let marker = Data("\"tool.execution_complete\"".utf8)
        guard raw.range(of: marker) != nil else { return ToolOutputCompactionResult() }
        guard let text = String(data: raw, encoding: .utf8) else { return ToolOutputCompactionResult() }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var userTurnCount = 0
        var lineTurnIndices = [Int](repeating: 0, count: lines.count)
        var toolNamesByCallID: [String: String] = [:]
        var candidateIndices: [Int] = []

        for (idx, line) in lines.enumerated() {
            let isUser = line.contains("\"user.message\"")
            let isStart = line.contains("\"tool.execution_start\"")
            let isAssistant = line.contains("\"assistant.message\"")
            let isComplete = line.contains("\"tool.execution_complete\"")
            guard isUser || isStart || isAssistant || isComplete else {
                lineTurnIndices[idx] = max(0, userTurnCount - 1)
                continue
            }
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = obj["type"] as? String else {
                lineTurnIndices[idx] = max(0, userTurnCount - 1)
                continue
            }
            if type == "user.message" {
                userTurnCount += 1
                lineTurnIndices[idx] = userTurnCount - 1
                continue
            }
            lineTurnIndices[idx] = max(0, userTurnCount - 1)
            let payload = obj["data"] as? [String: Any]
            if type == "tool.execution_start", let payload, let callID = payload["toolCallId"] as? String {
                if let server = payload["mcpServerName"] as? String, !server.isEmpty,
                   let tool = payload["mcpToolName"] as? String, !tool.isEmpty {
                    toolNamesByCallID[callID] = "\(server)/\(tool)"
                } else if let name = payload["toolName"] as? String, !name.isEmpty {
                    toolNamesByCallID[callID] = name
                }
            } else if type == "assistant.message", let requests = payload?["toolRequests"] as? [[String: Any]] {
                for req in requests {
                    if let callID = req["toolCallId"] as? String,
                       let name = req["name"] as? String, !name.isEmpty {
                        toolNamesByCallID[callID] = name
                    }
                }
            } else if type == "tool.execution_complete" {
                candidateIndices.append(idx)
            }
        }

        let keep = max(1, keepRecentTurns)
        let staleCutoffTurn = userTurnCount - keep
        guard staleCutoffTurn > 0, !candidateIndices.isEmpty else { return ToolOutputCompactionResult() }

        var result = ToolOutputCompactionResult()
        var outLines = lines
        for idx in candidateIndices {
            let turnIdx = lineTurnIndices[idx]
            guard turnIdx < staleCutoffTurn else { continue }
            let line = lines[idx]
            guard line.utf8.count > thresholdBytes,
                  let data = line.data(using: .utf8),
                  var event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  var payload = event["data"] as? [String: Any] else { continue }

            let callID = payload["toolCallId"] as? String
            let toolName = (payload["toolName"] as? String)
                ?? callID.flatMap { toolNamesByCallID[$0] }
            let turnAge = max(1, userTurnCount - turnIdx)
            var modified = false

            if var resultDict = payload["result"] as? [String: Any] {
                for field in ["content", "detailedContent"] {
                    if let value = resultDict[field] as? String,
                       value.utf8.count > thresholdBytes,
                       !ToolOutputPruner.isAlreadyCompacted(value) {
                        let compacted = ToolOutputPruner.compactStaleOutput(
                            value,
                            toolName: toolName,
                            callID: callID,
                            turnAge: turnAge,
                            thresholdBytes: thresholdBytes,
                            persistSpill: false
                        )
                        if compacted.utf8.count < value.utf8.count {
                            resultDict[field] = compacted
                            modified = true
                        }
                    }
                }
                if modified { payload["result"] = resultDict }
            } else if let resultStr = payload["result"] as? String,
                      resultStr.utf8.count > thresholdBytes,
                      !ToolOutputPruner.isAlreadyCompacted(resultStr) {
                let compacted = ToolOutputPruner.compactStaleOutput(
                    resultStr,
                    toolName: toolName,
                    callID: callID,
                    turnAge: turnAge,
                    thresholdBytes: thresholdBytes,
                    persistSpill: false
                )
                if compacted.utf8.count < resultStr.utf8.count {
                    payload["result"] = compacted
                    modified = true
                }
            }

            guard modified else { continue }
            event["data"] = payload
            if let encoded = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]),
               let encodedStr = String(data: encoded, encoding: .utf8),
               encodedStr.utf8.count < line.utf8.count {
                result.compactedOutputs += 1
                result.bytesSaved += Int64(line.utf8.count - encodedStr.utf8.count)
                outLines[idx] = encodedStr
            }
        }

        guard !dryRun, result.compactedOutputs > 0 else { return result }
        let outData = Data(outLines.joined(separator: "\n").utf8)
        let replaced = try writeAtomicallyIfUnchanged(
            outData,
            to: file,
            parent: parent,
            originalAttributes: attributes
        )
        return replaced ? result : ToolOutputCompactionResult()
    }

    private static func writeAtomicallyIfUnchanged(
        _ outData: Data,
        to file: URL,
        parent: URL,
        originalAttributes attributes: [FileAttributeKey: Any]
    ) throws -> Bool {
        let fm = FileManager.default
        let folderDate = try? parent.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let partial = parent.appendingPathComponent(".events.jsonl.compact-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: partial) }
        let mode: mode_t = (attributes[.posixPermissions] as? NSNumber).map { mode_t($0.uint16Value) } ?? 0o600
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            try outData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < outData.count {
                    let n = write(fd, base.advanced(by: written), outData.count - written)
                    if n <= 0 { throw CocoaError(.fileWriteUnknown) }
                    written += n
                }
            }
            guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
            close(fd)
        } catch {
            close(fd)
            throw error
        }
        guard !hasLiveRuntimeLock(in: parent) else { return false }
        let current = try fm.attributesOfItem(atPath: file.path)
        guard (current[.systemFileNumber] as? NSNumber) == (attributes[.systemFileNumber] as? NSNumber),
              (current[.size] as? NSNumber) == (attributes[.size] as? NSNumber),
              (current[.modificationDate] as? Date) == (attributes[.modificationDate] as? Date) else {
            return false
        }
        guard rename(partial.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let dirFD = open(parent.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
        if let date = attributes[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        if let folderDate { try? fm.setAttributes([.modificationDate: folderDate], ofItemAtPath: parent.path) }
        return true
    }

    /// Strips superseded `(CANTRIP HOME — data for this message ...)` and injected memory envelopes
    /// from older `user.message` events in a Copilot CLI session's `events.jsonl` before resume.
    /// Keeps each older turn's actual user text and event metadata (`id`, `parentId`, timestamps)
    /// intact; when `keepLatest` is true, the most recent `user.message` keeps its envelope intact.
    @discardableResult
    static func stripSupersededHomeEnvelopes(
        sessionID: String,
        in folder: URL = folder(),
        keepLatest: Bool = true,
        dryRun: Bool = false
    ) throws -> EnvelopeStripResult {
        guard !sessionID.isEmpty, !sessionID.contains("/"), sessionID != ".", sessionID != ".." else {
            return EnvelopeStripResult()
        }
        let log = folder.appendingPathComponent(sessionID).appendingPathComponent("events.jsonl")
        guard FileManager.default.fileExists(atPath: log.path) else { return EnvelopeStripResult() }
        return try stripSupersededHomeEnvelopes(in: log, keepLatest: keepLatest, dryRun: dryRun)
    }

    /// Returns true if any live Copilot runtime holds an `inuse.<pid>.lock` in `folder`.
    private static func hasLiveRuntimeLock(in folder: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names {
            let parts = name.split(separator: ".")
            guard parts.count == 3, parts[0] == "inuse", parts[2] == "lock",
                  let pid = pid_t(parts[1]), pid > 0 else { continue }
            if kill(pid, 0) == 0 || errno == EPERM { return true }
        }
        return false
    }

    @discardableResult
    static func stripSupersededHomeEnvelopes(
        in file: URL,
        keepLatest: Bool = true,
        dryRun: Bool = false
    ) throws -> EnvelopeStripResult {
        let fm = FileManager.default
        let parent = file.deletingLastPathComponent()
        // Never rewrite while a live Copilot CLI runtime holds the session directory lock.
        guard !hasLiveRuntimeLock(in: parent) else { return EnvelopeStripResult() }

        let attributes = try fm.attributesOfItem(atPath: file.path)
        let raw = try Data(contentsOf: file)
        let marker = Data(HomeRepeatedData.dataMarker.utf8)
        guard raw.range(of: marker) != nil else { return EnvelopeStripResult() }
        // Strict UTF-8 decoding only: never rewrite or lossily alter invalid UTF-8 transcripts.
        guard let text = String(data: raw, encoding: .utf8) else { return EnvelopeStripResult() }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var userLineIndices: [Int] = []
        for (idx, line) in lines.enumerated() where line.contains("\"user.message\"") {
            if let data = line.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["type"] as? String == "user.message" {
                userLineIndices.append(idx)
            }
        }
        let targetIndices: Set<Int>
        if keepLatest {
            targetIndices = Set(userLineIndices.dropLast())
        } else {
            targetIndices = Set(userLineIndices)
        }
        guard !targetIndices.isEmpty else { return EnvelopeStripResult() }

        var result = EnvelopeStripResult()
        var outLines = lines
        for idx in targetIndices {
            let line = lines[idx]
            guard line.contains(HomeRepeatedData.dataMarker),
                  let data = line.data(using: .utf8),
                  var event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  var payload = event["data"] as? [String: Any] else { continue }
            var modified = false
            for field in ["content", "transformedContent"] {
                if let value = payload[field] as? String, value.contains(HomeRepeatedData.dataMarker) {
                    let stripped = ConversationContextBuilder.stripInjectedEnvelopes(value)
                    if stripped.utf8.count < value.utf8.count {
                        payload[field] = stripped
                        modified = true
                    }
                }
            }
            guard modified else { continue }
            event["data"] = payload
            if let encoded = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]),
               let encodedStr = String(data: encoded, encoding: .utf8),
               encodedStr.utf8.count < line.utf8.count {
                result.messagesStripped += 1
                result.bytesSaved += Int64(line.utf8.count - encodedStr.utf8.count)
                outLines[idx] = encodedStr
            }
        }
        guard !dryRun, result.messagesStripped > 0 else { return result }

        let folderDate = try? parent.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let partial = parent.appendingPathComponent(".events.jsonl.strip-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: partial) }
        let outData = Data(outLines.joined(separator: "\n").utf8)
        let mode: mode_t = (attributes[.posixPermissions] as? NSNumber).map { mode_t($0.uint16Value) } ?? 0o600
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            try outData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < outData.count {
                    let n = write(fd, base.advanced(by: written), outData.count - written)
                    if n <= 0 { throw CocoaError(.fileWriteUnknown) }
                    written += n
                }
            }
            guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
            close(fd)
        } catch {
            close(fd)
            throw error
        }
        // Re-verify single-writer lock, inode, size, and mtime immediately before atomic rename.
        guard !hasLiveRuntimeLock(in: parent) else { return EnvelopeStripResult() }
        let current = try fm.attributesOfItem(atPath: file.path)
        guard (current[.systemFileNumber] as? NSNumber) == (attributes[.systemFileNumber] as? NSNumber),
              (current[.size] as? NSNumber) == (attributes[.size] as? NSNumber),
              (current[.modificationDate] as? Date) == (attributes[.modificationDate] as? Date) else {
            return EnvelopeStripResult()
        }
        guard rename(partial.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let dirFD = open(parent.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
        if let date = attributes[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        if let folderDate { try? fm.setAttributes([.modificationDate: folderDate], ofItemAtPath: parent.path) }
        return result
    }
}
