import Foundation

// MARK: - Supported Language Servers

enum LSPServerKind: String, CaseIterable, Codable, Hashable, Sendable {
    case sourcekit = "sourcekit-lsp"
    case clangd = "clangd"
    case typescript = "typescript-language-server"
    case pyright = "pyright-langserver"

    var binaryName: String { rawValue }

    var displayName: String {
        switch self {
        case .sourcekit: return "Swift (sourcekit-lsp)"
        case .clangd: return "C/C++/ObjC (clangd)"
        case .typescript: return "TypeScript/JS (typescript-language-server)"
        case .pyright: return "Python (pyright-langserver)"
        }
    }

    var defaultArguments: [String] {
        switch self {
        case .sourcekit:
            return []
        case .clangd:
            return ["--background-index=false", "--pch-storage=memory", "--log=error"]
        case .typescript:
            return ["--stdio"]
        case .pyright:
            return ["--stdio"]
        }
    }

    var supportedExtensions: Set<String> {
        switch self {
        case .sourcekit:
            return ["swift"]
        case .clangd:
            return ["c", "cc", "cpp", "cxx", "c++", "h", "hh", "hpp", "hxx", "m", "mm"]
        case .typescript:
            return ["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"]
        case .pyright:
            return ["py", "pyi"]
        }
    }

    /// Files or directory patterns indicating a configured project for this language server.
    var metadataMarkers: [String] {
        switch self {
        case .sourcekit:
            return ["Package.swift", "compile_commands.json", "buildServer.json", ".bsp", "*.xcodeproj", "*.xcworkspace"]
        case .clangd:
            return ["compile_commands.json", "build/compile_commands.json", ".clangd", "compile_flags.txt", "CMakeLists.txt"]
        case .typescript:
            return ["tsconfig.json", "jsconfig.json", "package.json"]
        case .pyright:
            return ["pyrightconfig.json", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt"]
        }
    }

    static func kind(forFilePath path: String) -> LSPServerKind? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        for kind in Self.allCases where kind.supportedExtensions.contains(ext) {
            return kind
        }
        return nil
    }

    static func languageID(forFilePath path: String) -> String? {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "swift": return "swift"
        case "c": return "c"
        case "cc", "cpp", "cxx", "c++", "h", "hh", "hpp", "hxx": return "cpp"
        case "m": return "objective-c"
        case "mm": return "objective-cpp"
        case "ts", "mts", "cts": return "typescript"
        case "tsx": return "typescriptreact"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "javascriptreact"
        case "py", "pyi": return "python"
        default: return nil
        }
    }

    func hasProjectMetadata(at directory: String, fileManager: FileManager = .default) -> Bool {
        var globSuffixes: [String] = []
        for marker in metadataMarkers {
            if marker.hasPrefix("*.") {
                globSuffixes.append(String(marker.dropFirst()))
            } else {
                let candidate = (directory as NSString).appendingPathComponent(marker)
                if fileManager.fileExists(atPath: candidate) {
                    return true
                }
            }
        }
        guard !globSuffixes.isEmpty,
              let entries = try? fileManager.contentsOfDirectory(atPath: directory) else {
            return false
        }
        return entries.contains { entry in
            globSuffixes.contains { suffix in entry.hasSuffix(suffix) }
        }
    }

    /// Walks up from `canonicalFile`'s directory to `canonicalWorkspace` (inclusive, never above)
    /// to find the nearest project root carrying metadata for this language server.
    func findProjectRoot(
        forFile canonicalFile: String,
        withinWorkspace canonicalWorkspace: String,
        fileManager: FileManager = .default
    ) -> String? {
        let wsPrefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        var current = (canonicalFile as NSString).deletingLastPathComponent
        while current == canonicalWorkspace || current.hasPrefix(wsPrefix) {
            if hasProjectMetadata(at: current, fileManager: fileManager) {
                return current
            }
            if current == canonicalWorkspace { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return nil
    }

    private static let ignoredSubdirs: Set<String> = [
        ".git", ".build", "build", "DerivedData", "node_modules", "Pods", ".venv", "venv",
        ".swiftpm", "dist", "out", "target", "__pycache__",
    ]

    /// Detects configured language projects inside `canonicalWorkspace` (root + depth-1 subdirs
    /// for monorepos), strictly staying inside `canonicalWorkspace`.
    static func detectWorkspaceProjects(
        in canonicalWorkspace: String,
        fileManager: FileManager = .default
    ) -> [(kind: LSPServerKind, projectRoot: String)] {
        var found: [(kind: LSPServerKind, projectRoot: String)] = []
        var seenKinds = Set<LSPServerKind>()
        for kind in Self.allCases where kind.hasProjectMetadata(at: canonicalWorkspace, fileManager: fileManager) {
            found.append((kind, canonicalWorkspace))
            seenKinds.insert(kind)
        }
        if seenKinds.count < Self.allCases.count,
           let entries = try? fileManager.contentsOfDirectory(atPath: canonicalWorkspace) {
            for entry in entries.sorted() where !entry.hasPrefix(".") && !ignoredSubdirs.contains(entry) {
                let candidate = (canonicalWorkspace as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fileManager.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let resolved = try? WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true),
                      resolved.hasPrefix(canonicalWorkspace + "/") else { continue }
                for kind in Self.allCases where !seenKinds.contains(kind)
                    && kind.hasProjectMetadata(at: resolved, fileManager: fileManager) {
                    found.append((kind, resolved))
                    seenKinds.insert(kind)
                }
            }
        }
        return found
    }
}

// MARK: - Errors

enum LSPError: LocalizedError, Equatable, Sendable {
    case workspaceBoundaryViolation(String)
    case unsupportedFileType(String)
    case missingProjectMetadata(server: LSPServerKind, workspace: String, expected: [String])
    case binaryNotInstalled(server: LSPServerKind, binary: String)
    case serverUnavailable(String)
    case timeout(String)
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .workspaceBoundaryViolation(let detail):
            return "LSP workspace boundary violation: \(detail)"
        case .unsupportedFileType(let path):
            return "No supported language server for '\((path as NSString).lastPathComponent)' (supported: Swift, C/C++/ObjC, TypeScript/JS, Python)."
        case .missingProjectMetadata(let server, _, let expected):
            return "\(server.displayName) skipped: no project metadata found in workspace (expected one of: \(expected.joined(separator: ", ")))."
        case .binaryNotInstalled(let server, let binary):
            return "\(server.displayName) is not installed on this Mac ('\(binary)' not found on trusted tool paths)."
        case .serverUnavailable(let detail):
            return "Language server unavailable: \(detail)"
        case .timeout(let detail):
            return "Language server timed out: \(detail)"
        case .protocolError(let detail):
            return "Language server protocol error: \(detail)"
        }
    }
}

// MARK: - Compact Domain Models

struct LSPLocation: Equatable, Hashable, Sendable {
    let relativePath: String
    let absolutePath: String
    /// 1-based line and column for agent ergonomics.
    let line: Int
    let column: Int
    let endLine: Int
    let endColumn: Int
    let preview: String?

    var formattedLine: String {
        if let preview, !preview.isEmpty {
            return "\(relativePath):\(line):\(column)  \(preview)"
        }
        return "\(relativePath):\(line):\(column)"
    }
}

struct LSPSymbol: Equatable, Hashable, Sendable {
    let name: String
    let kindName: String
    let containerName: String?
    let relativePath: String
    let absolutePath: String
    /// 1-based line and column.
    let line: Int
    let column: Int
    let detail: String?

    var formattedLine: String {
        let qualified = containerName.flatMap { $0.isEmpty ? nil : "\($0).\(name)" } ?? name
        let suffix = detail.flatMap { $0.isEmpty ? nil : " — \($0)" } ?? ""
        return "\(relativePath):\(line):\(column) [\(kindName)] \(qualified)\(suffix)"
    }
}

enum LSPDiagnosticSeverity: Int, Comparable, Codable, Hashable, Sendable {
    case error = 1
    case warning = 2
    case information = 3
    case hint = 4

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .error: return "error"
        case .warning: return "warning"
        case .information: return "info"
        case .hint: return "hint"
        }
    }

    static func parse(_ raw: String?) -> LSPDiagnosticSeverity? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "error", "errors": return .error
        case "warning", "warnings", "warn": return .warning
        case "info", "information": return .information
        case "hint", "hints", "all": return .hint
        default: return nil
        }
    }
}

struct LSPDiagnostic: Equatable, Hashable, Sendable {
    let relativePath: String
    let absolutePath: String
    /// 1-based line and column.
    let line: Int
    let column: Int
    let severity: LSPDiagnosticSeverity
    let code: String?
    let source: String?
    let message: String
}

// MARK: - Diagnostic Compactor

enum LSPDiagnosticCompactor {
    struct Options: Equatable, Sendable {
        var maxPerFile: Int
        var maxTotal: Int
        var maxCharacters: Int
        var maxMessageChars: Int
        var minSeverity: LSPDiagnosticSeverity
        var includeCleanSummary: Bool
    }

    /// Compact post-edit automatic feedback: errors & warnings only, nil when clean.
    static let postEditOptions = Options(
        maxPerFile: 10,
        maxTotal: 20,
        maxCharacters: 2_800,
        maxMessageChars: 220,
        minSeverity: .warning,
        includeCleanSummary: false
    )

    /// Explicit `diagnostics` MCP tool call: includes up to requested severity and reports clean state.
    static let toolOptions = Options(
        maxPerFile: 25,
        maxTotal: 50,
        maxCharacters: 6_000,
        maxMessageChars: 300,
        minSeverity: .hint,
        includeCleanSummary: true
    )

    private struct DedupeKey: Hashable {
        let path: String
        let line: Int
        let column: Int
        let severity: LSPDiagnosticSeverity
        let message: String
    }

    static func compact(_ diagnostics: [LSPDiagnostic], options: Options = postEditOptions) -> String? {
        let filtered = diagnostics.filter { $0.severity <= options.minSeverity }
        var seen = Set<DedupeKey>()
        var unique: [LSPDiagnostic] = []
        unique.reserveCapacity(filtered.count)
        for diag in filtered {
            let normalizedMsg = normalizeMessage(diag.message, limit: options.maxMessageChars)
            let key = DedupeKey(
                path: diag.relativePath,
                line: diag.line,
                column: diag.column,
                severity: diag.severity,
                message: normalizedMsg
            )
            if seen.insert(key).inserted {
                unique.append(LSPDiagnostic(
                    relativePath: diag.relativePath,
                    absolutePath: diag.absolutePath,
                    line: diag.line,
                    column: diag.column,
                    severity: diag.severity,
                    code: diag.code,
                    source: diag.source,
                    message: normalizedMsg
                ))
            }
        }
        guard !unique.isEmpty else {
            return options.includeCleanSummary ? "No diagnostics." : nil
        }

        unique.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity < rhs.severity }
            if lhs.relativePath != rhs.relativePath { return lhs.relativePath < rhs.relativePath }
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            if lhs.column != rhs.column { return lhs.column < rhs.column }
            return lhs.message < rhs.message
        }

        let errors = unique.filter { $0.severity == .error }.count
        let warnings = unique.filter { $0.severity == .warning }.count
        let others = unique.count - errors - warnings
        var summaryParts: [String] = []
        if errors > 0 { summaryParts.append("\(errors) error\(errors == 1 ? "" : "s")") }
        if warnings > 0 { summaryParts.append("\(warnings) warning\(warnings == 1 ? "" : "s")") }
        if others > 0 { summaryParts.append("\(others) info/hint") }
        let header = summaryParts.joined(separator: ", ") + ":"

        var lines: [String] = [header]
        var charCount = header.count
        var perFileCounts: [String: Int] = [:]
        var shown = 0

        for diag in unique {
            guard shown < options.maxTotal else { break }
            let fileCount = perFileCounts[diag.relativePath, default: 0]
            guard fileCount < options.maxPerFile else { continue }
            var tagParts: [String] = []
            if let source = diag.source, !source.isEmpty { tagParts.append(source) }
            if let code = diag.code, !code.isEmpty { tagParts.append(code) }
            let tag = tagParts.isEmpty ? "" : " [\(tagParts.joined(separator: " "))]"
            let line = "\(diag.relativePath):\(diag.line):\(diag.column) \(diag.severity.label): \(diag.message)\(tag)"
            let nextChars = charCount + 1 + line.count
            if shown > 0 && nextChars > options.maxCharacters {
                break
            }
            lines.append(line)
            charCount = nextChars
            perFileCounts[diag.relativePath] = fileCount + 1
            shown += 1
        }

        let omitted = unique.count - shown
        if omitted > 0 {
            lines.append("… +\(omitted) more diagnostic\(omitted == 1 ? "" : "s") omitted")
        }
        return TestOutputCompactor.redactSecrets(lines.joined(separator: "\n"))
    }

    private static func normalizeMessage(_ raw: String, limit: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(max(1, limit - 1))) + "…"
    }
}

// MARK: - URI & Symbol Helpers

enum LSPURI {
    static func fileURI(forPath path: String) -> String {
        URL(fileURLWithPath: path).absoluteString
    }

    static func filePath(fromURI uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
            return nil
        }
        return url.path
    }

    static func relativePath(_ canonicalPath: String, in canonicalWorkspace: String) -> String {
        let prefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        if canonicalPath.hasPrefix(prefix) {
            return String(canonicalPath.dropFirst(prefix.count))
        }
        return canonicalPath
    }

    static func symbolKindName(_ raw: Int) -> String {
        switch raw {
        case 1: return "file"
        case 2: return "module"
        case 3: return "namespace"
        case 4: return "package"
        case 5: return "class"
        case 6: return "method"
        case 7: return "property"
        case 8: return "field"
        case 9: return "constructor"
        case 10: return "enum"
        case 11: return "interface"
        case 12: return "function"
        case 13: return "variable"
        case 14: return "constant"
        case 15: return "string"
        case 16: return "number"
        case 17: return "boolean"
        case 18: return "array"
        case 19: return "object"
        case 20: return "key"
        case 21: return "null"
        case 22: return "enumMember"
        case 23: return "struct"
        case 24: return "event"
        case 25: return "operator"
        case 26: return "typeParameter"
        default: return "symbol"
        }
    }

    /// Reads one source line (1-based) for compact definition/reference previews, capped to 140 chars.
    static func sourceLinePreview(atPath path: String, line oneBasedLine: Int) -> String? {
        guard oneBasedLine >= 1,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]),
              data.count <= 2 * 1024 * 1024,
              let content = String(data: data, encoding: .utf8) else {
            return nil
        }
        var current = 1
        var lineStart = content.startIndex
        while current < oneBasedLine, lineStart < content.endIndex {
            guard let nl = content[lineStart...].firstIndex(of: "\n") else { return nil }
            lineStart = content.index(after: nl)
            current += 1
        }
        guard current == oneBasedLine, lineStart <= content.endIndex else { return nil }
        let lineEnd = content[lineStart...].firstIndex(of: "\n") ?? content.endIndex
        let trimmed = content[lineStart..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count <= 140 ? trimmed : String(trimmed.prefix(139)) + "…"
    }
}
