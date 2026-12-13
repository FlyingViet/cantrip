import Foundation

// MARK: - Wire Models (Shared by iOS, Unfolded iPhone Duo, and macOS Home Window)

struct CantripTurnCheckpointFileChange: Decodable, Equatable, Identifiable, Hashable {
    var id: String { path }
    let path: String
    var oldPath: String? = nil
    let status: String
    let additions: Int
    let deletions: Int
    var isBinary: Bool? = nil

    var fileName: String {
        (path as NSString).lastPathComponent
    }

    var directoryPath: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    var statusBadge: String {
        switch status {
        case "added": return "A"
        case "deleted": return "D"
        case "renamed": return "R"
        default: return "M"
        }
    }
}

struct CantripTurnCheckpointSummary: Decodable, Equatable, Identifiable, Hashable {
    var id: String { checkpointID }
    let checkpointID: String
    let fileCount: Int
    let additions: Int
    let deletions: Int
    var kind: String? = nil
    var parentCheckpointID: String? = nil
    var files: [CantripTurnCheckpointFileChange]? = nil
    var createdAt: TimeInterval? = nil

    var pillLabel: String {
        fileCount == 1 ? "1 file" : "\(fileCount) files"
    }
}

struct CantripTurnCheckpointRecord: Decodable, Equatable, Identifiable {
    let id: String
    let checkpointID: String
    let sessionID: String
    let messageID: String
    let beforeTree: String
    let afterTree: String
    let fileCount: Int
    let additions: Int
    let deletions: Int
    var kind: String? = nil
    var parentCheckpointID: String? = nil
    var files: [CantripTurnCheckpointFileChange]? = nil
    var createdAt: TimeInterval? = nil
}

struct CantripTurnDiffLine: Decodable, Equatable, Identifiable, Hashable {
    let kind: String
    let oldLine: Int?
    let newLine: Int?
    let text: String

    var id: String {
        "\(kind):\(oldLine ?? -1):\(newLine ?? -1):\(text.hashValue)"
    }

    var anchorLineNumber: Int? {
        newLine ?? oldLine
    }

    var prefixSymbol: String {
        switch kind {
        case "added": return "+"
        case "removed": return "-"
        default: return " "
        }
    }
}

struct CantripTurnDiffHunk: Decodable, Equatable, Identifiable, Hashable {
    var id: String { "\(header)#\(oldStart)#\(newStart)" }
    let header: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let lines: [CantripTurnDiffLine]

    var hasChanges: Bool {
        lines.contains { $0.kind == "added" || $0.kind == "removed" }
    }
}

struct CantripTurnDiffFile: Decodable, Equatable, Identifiable, Hashable {
    var id: String { path }
    let path: String
    var oldPath: String? = nil
    let status: String
    let additions: Int
    let deletions: Int
    var isBinary: Bool? = nil
    var truncated: Bool? = nil
    let hunks: [CantripTurnDiffHunk]

    var fileName: String { (path as NSString).lastPathComponent }
    var directoryPath: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }
    var statusBadge: String {
        switch status {
        case "added": return "A"
        case "deleted": return "D"
        case "renamed": return "R"
        default: return "M"
        }
    }
}

struct CantripTurnDiffResponse: Decodable, Equatable {
    let checkpoint: CantripTurnCheckpointRecord
    let files: [CantripTurnDiffFile]
    let truncated: Bool
    var truncatedReason: String? = nil
}

struct CantripTurnRevertResponse: Decodable, Equatable {
    let reverted: Bool
    let revertedFiles: [String]
    var undoCheckpoint: CantripTurnCheckpointRecord? = nil
}

struct CantripRevertConflictPayload: Decodable, Equatable {
    let conflict: Bool?
    let conflictingFiles: [String]
    let error: String
}

struct CantripRevertConflictError: LocalizedError, Equatable {
    let conflictingFiles: [String]
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Inline Review Comments & Structured Composer Prompt Batching

struct CantripInlineDiffComment: Identifiable, Equatable, Hashable {
    let id: UUID
    let filePath: String
    let lineNumber: Int
    let lineKind: String
    let hunkHeader: String
    let hunkSnippet: String
    var note: String

    init(
        id: UUID = UUID(),
        filePath: String,
        lineNumber: Int,
        lineKind: String,
        hunkHeader: String,
        hunkSnippet: String,
        note: String
    ) {
        self.id = id
        self.filePath = filePath
        self.lineNumber = lineNumber
        self.lineKind = lineKind
        self.hunkHeader = hunkHeader
        self.hunkSnippet = hunkSnippet
        self.note = note
    }

    var anchorKey: String {
        "\(filePath)::\(lineKind)::\(lineNumber)"
    }

    /// Formats a compact, surrounding hunk excerpt centered on `targetIndex` inside `hunk.lines`.
    static func snippet(in hunk: CantripTurnDiffHunk, around targetIndex: Int, radius: Int = 2) -> String {
        guard !hunk.lines.isEmpty else { return "" }
        let clamped = min(max(0, targetIndex), hunk.lines.count - 1)
        let lo = max(0, clamped - radius)
        let hi = min(hunk.lines.count - 1, clamped + radius)
        return hunk.lines[lo...hi].map { line in
            let marker = line.prefixSymbol
            return "\(marker)\(line.text)"
        }.joined(separator: "\n")
    }

    /// Formats all inline comments into one structured follow-up prompt grouped by `file:line`
    /// with hunk excerpts so the agent gets exact context in a single turn.
    static func formatReviewPrompt(_ comments: [CantripInlineDiffComment]) -> String {
        let cleaned = comments.compactMap { item -> CantripInlineDiffComment? in
            let trimmed = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var copy = item
            copy.note = trimmed
            return copy
        }
        guard !cleaned.isEmpty else { return "" }
        let sorted = cleaned.sorted { lhs, rhs in
            if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
            return lhs.lineNumber < rhs.lineNumber
        }
        var lines: [String] = [
            "Please address these review comments on the changes from the previous turn:",
            "",
        ]
        for (idx, item) in sorted.enumerated() {
            lines.append("\(idx + 1). `\(item.filePath):\(item.lineNumber)` — \(item.note)")
            if !item.hunkSnippet.isEmpty {
                let header = item.hunkHeader.isEmpty ? "" : "\(item.hunkHeader)\n"
                lines.append("```diff")
                lines.append("\(header)\(item.hunkSnippet)")
                lines.append("```")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - API & Model Extensions

extension CantripRemoteAPI {
    func turnCheckpointDiff(
        sessionID: String,
        checkpointID: String,
        pathFilter: String? = nil
    ) async throws -> CantripTurnDiffResponse {
        guard UUID(uuidString: sessionID) != nil, UUID(uuidString: checkpointID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        var target = URLComponents()
        target.path = "/api/v1/sessions/\(sessionID)/checkpoints/\(checkpointID)/diff"
        if let pathFilter, !pathFilter.isEmpty {
            target.queryItems = [URLQueryItem(name: "path", value: pathFilter)]
        }
        guard let urlPath = target.string else { throw CantripRemoteError.invalidResponse }
        return try await request(path: urlPath)
    }

    func revertTurnCheckpoint(
        sessionID: String,
        checkpointID: String,
        scope: String,
        path: String? = nil,
        force: Bool = false
    ) async throws -> CantripTurnRevertResponse {
        guard UUID(uuidString: sessionID) != nil, UUID(uuidString: checkpointID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        struct RevertRequest: Encodable {
            let scope: String
            let path: String?
            let force: Bool
        }
        let body = try JSONEncoder().encode(RevertRequest(scope: scope, path: path, force: force))
        return try await request(
            path: "/api/v1/sessions/\(sessionID)/checkpoints/\(checkpointID)/revert",
            method: "POST",
            body: body
        )
    }
}

extension CantripRemoteModel {
    func turnCheckpointDiff(
        sessionID: String,
        checkpointID: String,
        pathFilter: String? = nil
    ) async throws -> CantripTurnDiffResponse {
        let generation = configurationGeneration
        let response = try await performHistoryRead {
            try await $0.turnCheckpointDiff(sessionID: sessionID, checkpointID: checkpointID, pathFilter: pathFilter)
        }
        guard generation == configurationGeneration else { throw CancellationError() }
        return response
    }

    func revertTurnCheckpoint(
        sessionID: String,
        checkpointID: String,
        scope: String,
        path: String? = nil,
        force: Bool = false
    ) async throws -> CantripTurnRevertResponse {
        let generation = configurationGeneration
        let response = try await performIndependentWrite {
            try await $0.revertTurnCheckpoint(
                sessionID: sessionID,
                checkpointID: checkpointID,
                scope: scope,
                path: path,
                force: force
            )
        }
        guard generation == configurationGeneration else { throw CancellationError() }
        return response
    }
}
