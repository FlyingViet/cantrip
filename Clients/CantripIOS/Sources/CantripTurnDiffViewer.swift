import SwiftUI

// MARK: - Lightweight Native Syntax Highlighter

enum CantripCodeSyntaxHighlighter {
    static let maxHighlightChars = 2_000

    private static let swiftKeywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "do", "else", "enum", "extension", "false", "for", "func",
        "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "nil",
        "nonisolated", "open", "override", "private", "protocol", "public", "repeat",
        "return", "self", "Self", "some", "static", "struct", "super", "switch", "throw",
        "throws", "true", "try", "typealias", "var", "where", "while",
    ]
    private static let jsKeywords: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
        "delete", "else", "enum", "export", "extends", "false", "finally", "for", "from",
        "function", "if", "implements", "import", "in", "interface", "let", "new", "null",
        "of", "private", "protected", "public", "readonly", "return", "static", "super",
        "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "while",
    ]
    private static let pyKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
        "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import",
        "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return",
        "True", "try", "while", "with", "yield",
    ]
    private static let goRustKeywords: Set<String> = [
        "as", "async", "await", "break", "chan", "const", "continue", "crate", "default",
        "defer", "else", "enum", "extern", "false", "fn", "for", "func", "go", "if", "impl",
        "import", "in", "interface", "let", "loop", "map", "match", "mod", "move", "mut",
        "nil", "package", "pub", "range", "ref", "return", "select", "self", "Self", "static",
        "struct", "super", "switch", "trait", "true", "type", "unsafe", "use", "var", "where", "while",
    ]

    enum Language {
        case swift, javascript, python, goRust, json, shell, sql, plain

        static func detect(filePath: String) -> Language {
            let ext = (filePath as NSString).pathExtension.lowercased()
            switch ext {
            case "swift": return .swift
            case "js", "jsx", "ts", "tsx", "mjs", "cjs": return .javascript
            case "py": return .python
            case "go", "rs", "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt": return .goRust
            case "json", "jsonc": return .json
            case "sh", "bash", "zsh", "yml", "yaml", "toml": return .shell
            case "sql": return .sql
            default: return .plain
            }
        }
    }

    static func highlight(
        _ line: String,
        filePath: String,
        colorScheme: ColorScheme
    ) -> AttributedString {
        var result = AttributedString(line)
        guard !line.isEmpty, line.count <= maxHighlightChars else { return result }
        let lang = Language.detect(filePath: filePath)
        guard lang != .plain else { return result }

        let keywordColor: Color = colorScheme == .dark
            ? Color(red: 0.99, green: 0.45, blue: 0.72)
            : Color(red: 0.68, green: 0.11, blue: 0.47)
        let stringColor: Color = colorScheme == .dark
            ? Color(red: 0.99, green: 0.56, blue: 0.40)
            : Color(red: 0.74, green: 0.24, blue: 0.08)
        let commentColor: Color = colorScheme == .dark
            ? Color(red: 0.60, green: 0.68, blue: 0.74)
            : Color(red: 0.28, green: 0.33, blue: 0.38)
        let numberColor: Color = colorScheme == .dark
            ? Color(red: 0.85, green: 0.78, blue: 0.46)
            : Color(red: 0.09, green: 0.31, blue: 0.63)
        let typeColor: Color = colorScheme == .dark
            ? Color(red: 0.55, green: 0.84, blue: 0.99)
            : Color(red: 0.06, green: 0.38, blue: 0.52)

        let keywords: Set<String> = switch lang {
        case .swift: swiftKeywords
        case .javascript: jsKeywords
        case .python: pyKeywords
        case .goRust: goRustKeywords
        case .sql: ["SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "IF", "NOT", "EXISTS", "ORDER", "BY", "LIMIT", "JOIN", "ON", "AND", "OR", "NULL", "PRIMARY", "KEY", "TEXT", "INTEGER", "REAL"]
        case .json: ["true", "false", "null"]
        case .shell: ["if", "then", "else", "fi", "for", "do", "done", "case", "esac", "export", "local", "return", "function", "true", "false"]
        case .plain: []
        }

        let chars = Array(line)
        let count = chars.count
        var i = 0

        func applyColor(_ color: Color, charStart: Int, charEnd: Int) {
            guard charStart < charEnd,
                  let sIdx = line.index(line.startIndex, offsetBy: charStart, limitedBy: line.endIndex),
                  let eIdx = line.index(line.startIndex, offsetBy: charEnd, limitedBy: line.endIndex),
                  let attrStart = AttributedString.Index(sIdx, within: result),
                  let attrEnd = AttributedString.Index(eIdx, within: result) else {
                return
            }
            result[attrStart..<attrEnd].foregroundColor = color
        }

        while i < count {
            let c = chars[i]
            // Single-line comments
            if (lang == .swift || lang == .javascript || lang == .goRust || lang == .json),
               c == "/", i + 1 < count, chars[i + 1] == "/" {
                applyColor(commentColor, charStart: i, charEnd: count)
                break
            }
            if (lang == .python || lang == .shell), c == "#" {
                applyColor(commentColor, charStart: i, charEnd: count)
                break
            }
            if lang == .sql, c == "-", i + 1 < count, chars[i + 1] == "-" {
                applyColor(commentColor, charStart: i, charEnd: count)
                break
            }
            // Quoted strings
            if c == "\"" || c == "'" || (lang == .javascript && c == "`") {
                let quote = c
                let start = i
                i += 1
                while i < count {
                    if chars[i] == "\\" && i + 1 < count {
                        i += 2
                        continue
                    }
                    if chars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                applyColor(stringColor, charStart: start, charEnd: i)
                continue
            }
            // Numbers
            if c.isNumber, (i == 0 || !(chars[i - 1].isLetter || chars[i - 1] == "_")) {
                let start = i
                i += 1
                while i < count && (chars[i].isHexDigit || chars[i] == "." || chars[i] == "_" || chars[i] == "x" || chars[i] == "X") {
                    i += 1
                }
                applyColor(numberColor, charStart: start, charEnd: i)
                continue
            }
            // Identifiers / Keywords / Types / Swift Attributes
            if c.isLetter || c == "_" || (lang == .swift && c == "@") {
                let start = i
                i += 1
                while i < count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    i += 1
                }
                let word = String(chars[start..<i])
                if lang == .swift && word.hasPrefix("@") {
                    applyColor(keywordColor, charStart: start, charEnd: i)
                } else if keywords.contains(word) || (lang == .sql && keywords.contains(word.uppercased())) {
                    applyColor(keywordColor, charStart: start, charEnd: i)
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    applyColor(typeColor, charStart: start, charEnd: i)
                }
                continue
            }
            i += 1
        }
        return result
    }
}

// MARK: - Accessible Semantic Diff Palette (WCAG AA >= 4.5:1 in Light & Dark)

enum CantripDiffPalette {
    static func addedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.44, green: 0.91, blue: 0.56)
            : Color(red: 0.07, green: 0.39, blue: 0.16)
    }

    static func removedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 1.00, green: 0.52, blue: 0.50)
            : Color(red: 0.64, green: 0.06, blue: 0.15)
    }

    static func addedRowTint(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.green.opacity(0.18)
            : Color(red: 0.07, green: 0.55, blue: 0.22).opacity(0.10)
    }

    static func removedRowTint(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.red.opacity(0.19)
            : Color(red: 0.75, green: 0.10, blue: 0.18).opacity(0.09)
    }
}

// MARK: - Compact Turn Pill (`K files · +N −M`)

struct CantripTurnCheckpointPill: View {
    let checkpoint: CantripTurnCheckpointSummary
    let sessionID: String
    let remote: CantripRemoteModel
    var onComposeReviewPrompt: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingSheet = false

    private var pillBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    var body: some View {
        Button {
            showingSheet = true
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            pillIcon
                            Text(checkpoint.kind == "revert" ? "Revert · \(checkpoint.pillLabel)" : checkpoint.pillLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            pillCounts
                            Spacer(minLength: 4)
                            Text("Diff")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 8)
                } else {
                    HStack(spacing: 8) {
                        pillIcon
                        Text(checkpoint.kind == "revert" ? "Revert · \(checkpoint.pillLabel)" : checkpoint.pillLabel)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        pillCounts
                        Spacer(minLength: 4)
                        Text("Diff")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 32)
            #endif
            .background(pillBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(checkpoint.pillLabel), \(checkpoint.additions) additions, \(checkpoint.deletions) deletions. Open diff viewer.")
        .sheet(isPresented: $showingSheet) {
            CantripTurnDiffSheet(
                summary: checkpoint,
                sessionID: sessionID,
                remote: remote,
                onComposeReviewPrompt: { prompt in
                    showingSheet = false
                    onComposeReviewPrompt?(prompt)
                }
            )
            #if os(macOS)
            .frame(minWidth: 780, idealWidth: 980, minHeight: 560, idealHeight: 720)
            #else
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            #endif
        }
    }

    private var pillIcon: some View {
        Image(systemName: checkpoint.kind == "revert" ? "arrow.uturn.backward.circle.fill" : "doc.text.magnifyingglass")
            .font(.caption.weight(.semibold))
            .foregroundStyle(checkpoint.kind == "revert" ? .orange : Color.accentColor)
    }

    @ViewBuilder
    private var pillCounts: some View {
        if checkpoint.additions > 0 {
            Text("+\(checkpoint.additions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(CantripDiffPalette.addedText(colorScheme))
        }
        if checkpoint.deletions > 0 {
            Text("−\(checkpoint.deletions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(CantripDiffPalette.removedText(colorScheme))
        }
    }
}

// MARK: - Native Adaptive Turn Diff Sheet (Folded iPhone + Unfolded Duo Two-Pane + macOS)

struct CantripTurnDiffSheet: View {
    let summary: CantripTurnCheckpointSummary
    let sessionID: String
    let remote: CantripRemoteModel
    var onComposeReviewPrompt: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var diffResponse: CantripTurnDiffResponse?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var selectedFilePath: String?
    @State private var collapsedHunks: Set<String> = []
    @State private var showUnchangedContext = true
    @State private var wrapLines = false
    @State private var didInitializeWrapDefault = false

    // Inline review comments keyed by anchorKey
    @State private var comments: [String: CantripInlineDiffComment] = [:]
    @State private var activeCommentAnchor: ActiveLineDraft?
    @State private var draftNoteText = ""
    @State private var confirmingDiscardComments = false

    // Conflict-guarded revert & undo state
    @State private var isReverting = false
    @State private var pendingConflict: PendingConflictConfirmation?
    @State private var revertBanner: RevertBannerState?
    @State private var revertError: String?
    @State private var revertedPaths: Set<String> = []
    @State private var revertedWholeTurn = false

    private struct ActiveLineDraft: Equatable {
        let filePath: String
        let lineNumber: Int
        let lineKind: String
        let hunkHeader: String
        let hunkSnippet: String
        var anchorKey: String { "\(filePath)::\(lineKind)::\(lineNumber)" }
    }

    private struct PendingConflictConfirmation: Identifiable {
        let id = UUID()
        let checkpointID: String
        let scope: String
        let filePath: String?
        let conflictingFiles: [String]
        let message: String
    }

    private struct RevertBannerState: Equatable {
        let message: String
        let undoCheckpointID: String?
        let isUndoAction: Bool
    }

    private enum SplitMode {
        case compact
        case duoSplit(SettingsDuoSplitLayout.Metrics)
        case standardTwoPane(sidebarWidth: CGFloat)
    }

    private func splitMode(for width: CGFloat) -> SplitMode {
        if displayTraits.isUnfoldedDuo {
            return .duoSplit(SettingsDuoSplitLayout.metrics(totalWidth: width, isLandscape: displayTraits.isLandscape))
        }
        if !displayTraits.isFolded && width >= 680 {
            return .standardTwoPane(sidebarWidth: min(290, max(235, floor(width * 0.28))))
        }
        return .compact
    }

    private var files: [CantripTurnDiffFile] {
        diffResponse?.files ?? []
    }

    private var selectedFile: CantripTurnDiffFile? {
        if let selectedFilePath, let match = files.first(where: { $0.path == selectedFilePath }) {
            return match
        }
        return files.first
    }

    private var sortedComments: [CantripInlineDiffComment] {
        comments.values.sorted { lhs, rhs in
            if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
            return lhs.lineNumber < rhs.lineNumber
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let mode = splitMode(for: geo.size.width)
                VStack(spacing: 0) {
                    if let banner = revertBanner {
                        revertSuccessBanner(banner)
                    }
                    if let conflict = pendingConflict {
                        conflictResolutionBanner(conflict)
                    }
                    if let revertError {
                        errorBanner(revertError) { self.revertError = nil }
                    }
                    if diffResponse?.truncated == true, let reason = diffResponse?.truncatedReason {
                        truncationBanner(reason)
                    }
                    contentBody(mode: mode)
                    if !sortedComments.isEmpty && onComposeReviewPrompt != nil {
                        reviewFooterBar
                    }
                }
                .onAppear {
                    if !didInitializeWrapDefault {
                        didInitializeWrapDefault = true
                        if case .compact = mode { wrapLines = true }
                    }
                }
            }
            .navigationTitle(summary.pillLabel)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .interactiveDismissDisabled(!sortedComments.isEmpty)
            .confirmationDialog(
                "Discard \(sortedComments.count) unsaved inline \(sortedComments.count == 1 ? "comment" : "comments")?",
                isPresented: $confirmingDiscardComments,
                titleVisibility: .visible
            ) {
                Button("Add Comments to Composer") {
                    let prompt = CantripInlineDiffComment.formatReviewPrompt(sortedComments)
                    if !prompt.isEmpty { onComposeReviewPrompt?(prompt) }
                }
                Button("Discard Comments", role: .destructive) {
                    comments.removeAll()
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        if !sortedComments.isEmpty && onComposeReviewPrompt != nil {
                            confirmingDiscardComments = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        wrapLines.toggle()
                    } label: {
                        Label(wrapLines ? "Unwrap" : "Wrap", systemImage: wrapLines ? "arrow.left.and.right.text.vertical" : "text.alignleft")
                    }
                    .help(wrapLines ? "Switch to horizontal code scroll" : "Wrap long code lines")

                    Button {
                        showUnchangedContext.toggle()
                    } label: {
                        Label(showUnchangedContext ? "Hide Context" : "Show Context",
                              systemImage: showUnchangedContext ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                    }
                    .help(showUnchangedContext ? "Collapse unchanged context lines" : "Show unchanged context lines")

                    Menu {
                        if let file = selectedFile {
                            let fileAlreadyReverted = revertedWholeTurn || revertedPaths.contains(file.path)
                            Button(role: .destructive) {
                                triggerRevert(checkpointID: summary.checkpointID, scope: "file", path: file.path, force: false)
                            } label: {
                                Label(
                                    fileAlreadyReverted ? "\(file.fileName) Reverted" : "Revert \(file.fileName)",
                                    systemImage: fileAlreadyReverted ? "checkmark.circle" : "arrow.uturn.backward"
                                )
                            }
                            .disabled(isReverting || fileAlreadyReverted)
                        }
                        Button(role: .destructive) {
                            triggerRevert(checkpointID: summary.checkpointID, scope: "turn", path: nil, force: false)
                        } label: {
                            Label(
                                revertedWholeTurn ? "Turn Reverted" : "Revert Entire Turn (\(summary.pillLabel))",
                                systemImage: revertedWholeTurn ? "checkmark.circle" : "arrow.uturn.backward.circle"
                            )
                        }
                        .disabled(isReverting || revertedWholeTurn)

                        Divider()
                        Button {
                            toggleAllHunks(collapse: true)
                        } label: {
                            Label("Collapse All Hunks", systemImage: "chevron.up.chevron.down")
                        }
                        Button {
                            toggleAllHunks(collapse: false)
                        } label: {
                            Label("Expand All Hunks", systemImage: "arrow.up.and.down")
                        }
                    } label: {
                        if isReverting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Revert", systemImage: "arrow.uturn.backward")
                        }
                    }
                    .disabled(isReverting || files.isEmpty)
                }
            }
            .task {
                await loadDiff(pathFilter: nil)
            }
        }
    }

    @ViewBuilder
    private func contentBody(mode: SplitMode) -> some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading turn diff…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(loadError)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                Button("Retry") {
                    Task { await loadDiff(pathFilter: nil) }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if files.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("No file differences recorded in this checkpoint.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch mode {
            case .duoSplit(let metrics):
                // Hinge-aware Unfolded iPhone Duo layout:
                // Upright keeps the file list strictly in leadingWidth, leaves hingeGap clear on the hinge,
                // and renders the diff in trailingWidth; Landscape uses a bounded sidebar + divider.
                HStack(spacing: 0) {
                    fileSidebar
                        .frame(width: metrics.leadingWidth)
                    if metrics.hingeGap > 0 {
                        Color.clear
                            .frame(width: metrics.hingeGap)
                    } else {
                        Divider()
                    }
                    if let file = selectedFile {
                        fileDiffPane(file)
                            .frame(width: metrics.trailingWidth)
                            .frame(maxHeight: .infinity)
                    }
                }
            case .standardTwoPane(let sidebarWidth):
                HStack(spacing: 0) {
                    fileSidebar
                        .frame(width: sidebarWidth)
                    Divider()
                    if let file = selectedFile {
                        fileDiffPane(file)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            case .compact:
                // Folded iPhone / narrow split: horizontal file selector chips + focused diff pane
                VStack(spacing: 0) {
                    compactFileStrip
                    Divider()
                    if let file = selectedFile {
                        fileDiffPane(file)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    // MARK: - Two-Pane File Sidebar (Unfolded Duo + macOS)

    private var fileSidebar: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("CHANGED FILES")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("+\(summary.additions) −\(summary.deletions)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                ForEach(files) { file in
                    let isSelected = selectedFile?.path == file.path
                    let fileCommentCount = comments.values.filter { $0.filePath == file.path }.count
                    Button {
                        selectedFilePath = file.path
                    } label: {
                        HStack(spacing: 8) {
                            statusBadgeView(file.statusBadge, status: file.status)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.fileName)
                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                if !file.directoryPath.isEmpty {
                                    Text(file.directoryPath)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 2) {
                                HStack(spacing: 4) {
                                    if file.additions > 0 {
                                        Text("+\(file.additions)").foregroundStyle(CantripDiffPalette.addedText(colorScheme))
                                    }
                                    if file.deletions > 0 {
                                        Text("−\(file.deletions)").foregroundStyle(CantripDiffPalette.removedText(colorScheme))
                                    }
                                }
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                if revertedWholeTurn || revertedPaths.contains(file.path) {
                                    Text("Reverted")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                } else if fileCommentCount > 0 {
                                    Label("\(fileCommentCount)", systemImage: "text.bubble.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        #if os(iOS)
                        .frame(minHeight: 46)
                        #else
                        .padding(.vertical, 6)
                        #endif
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6)
                }
            }
            .padding(.bottom, 16)
        }
    }

    // MARK: - Compact File Strip (Folded iPhone)

    private var compactFileStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(files) { file in
                    let isSelected = selectedFile?.path == file.path
                    let fileCommentCount = comments.values.filter { $0.filePath == file.path }.count
                    Button {
                        selectedFilePath = file.path
                    } label: {
                        HStack(spacing: 6) {
                            statusBadgeView(file.statusBadge, status: file.status)
                            Text(file.fileName)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(CantripDiffPalette.addedText(colorScheme))
                            }
                            if file.deletions > 0 {
                                Text("−\(file.deletions)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(CantripDiffPalette.removedText(colorScheme))
                            }
                            if fileCommentCount > 0 {
                                Text("(\(fileCommentCount))")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    // MARK: - File Diff Pane

    private func fileDiffPane(_ file: CantripTurnDiffFile) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                // File Header Bar (stacks cleanly at accessibility Dynamic Type sizes)
                let fileReverted = revertedWholeTurn || revertedPaths.contains(file.path)
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .center, spacing: 8) {
                                statusBadgeView(file.statusBadge, status: file.status)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.path)
                                        .font(.footnote.monospaced().weight(.semibold))
                                        .textSelection(.enabled)
                                    if let oldPath = file.oldPath, oldPath != file.path {
                                        Text("Renamed from \(oldPath)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            revertFileButton(file: file, alreadyReverted: fileReverted)
                        }
                    } else {
                        HStack(alignment: .center, spacing: 8) {
                            statusBadgeView(file.statusBadge, status: file.status)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.path)
                                    .font(.footnote.monospaced().weight(.semibold))
                                    .textSelection(.enabled)
                                if let oldPath = file.oldPath, oldPath != file.path {
                                    Text("Renamed from \(oldPath)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            revertFileButton(file: file, alreadyReverted: fileReverted)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)

                if onComposeReviewPrompt != nil {
                    Label("Tap any line or + icon to attach an inline review comment.", systemImage: "plus.bubble")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                }

                if file.isBinary == true {
                    Label("Binary file changed — textual diff unavailable.", systemImage: "doc.zipper")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(14)
                } else if file.hunks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(file.truncated == true
                             ? "This file was omitted from the combined diff due to size limits."
                             : "No textual hunk changes (file mode or empty file).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if file.truncated == true {
                            Button("Load This File's Diff") {
                                Task { await loadSingleFileDiff(path: file.path) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(14)
                } else {
                    ForEach(file.hunks) { hunk in
                        hunkView(file: file, hunk: hunk)
                    }
                    if file.truncated == true {
                        HStack {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.orange)
                            Text("File diff truncated at display guard limit.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Load Full File") {
                                Task { await loadSingleFileDiff(path: file.path) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    private func hunkView(file: CantripTurnDiffFile, hunk: CantripTurnDiffHunk) -> some View {
        let hunkKey = "\(file.path)::\(hunk.id)"
        let isCollapsed = collapsedHunks.contains(hunkKey)
        let visibleLines: [(offset: Int, line: CantripTurnDiffLine)] = hunk.lines.enumerated().compactMap { offset, line in
            (showUnchangedContext || line.kind != "context") ? (offset: offset, line: line) : nil
        }

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isCollapsed { collapsedHunks.remove(hunkKey) } else { collapsedHunks.insert(hunkKey) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                    Text(hunk.header)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(hunk.lines.count) lines")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .padding(.vertical, 6)
                #endif
                .background(Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.08))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                if wrapLines {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleLines, id: \.offset) { item in
                            diffLineRow(file: file, hunk: hunk, index: item.offset, line: item.line)
                        }
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(visibleLines, id: \.offset) { item in
                                diffLineRow(file: file, hunk: hunk, index: item.offset, line: item.line)
                            }
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func diffLineRow(
        file: CantripTurnDiffFile,
        hunk: CantripTurnDiffHunk,
        index: Int,
        line: CantripTurnDiffLine
    ) -> some View {
        let lineNum = line.anchorLineNumber ?? (index + 1)
        let anchorKey = "\(file.path)::\(line.kind)::\(lineNum)"
        let existingComment = comments[anchorKey]
        let isEditing = activeCommentAnchor?.anchorKey == anchorKey

        let rowTint: Color = switch line.kind {
        case "added":
            CantripDiffPalette.addedRowTint(colorScheme)
        case "removed":
            CantripDiffPalette.removedRowTint(colorScheme)
        default:
            Color.clear
        }

        let gutterTint: Color = switch line.kind {
        case "added": CantripDiffPalette.addedText(colorScheme)
        case "removed": CantripDiffPalette.removedText(colorScheme)
        default: .secondary
        }

        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard onComposeReviewPrompt != nil else { return }
                let draft = ActiveLineDraft(
                    filePath: file.path,
                    lineNumber: lineNum,
                    lineKind: line.kind,
                    hunkHeader: hunk.header,
                    hunkSnippet: CantripInlineDiffComment.snippet(in: hunk, around: index)
                )
                if activeCommentAnchor == draft {
                    activeCommentAnchor = nil
                    draftNoteText = ""
                } else {
                    activeCommentAnchor = draft
                    draftNoteText = existingComment?.note ?? ""
                }
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    if onComposeReviewPrompt != nil {
                        Image(systemName: existingComment != nil ? "text.bubble.fill" : "plus.bubble")
                            .font(.caption2)
                            .foregroundStyle(existingComment != nil ? Color.accentColor : Color.secondary.opacity(0.55))
                            .frame(width: 14, alignment: .center)
                            .padding(.top, 2)
                    }
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                    Text(line.newLine.map(String.init) ?? "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                    Text(line.prefixSymbol)
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(gutterTint)
                        .frame(width: 12, alignment: .center)
                    Text(CantripCodeSyntaxHighlighter.highlight(line.text, filePath: file.path, colorScheme: colorScheme))
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: !wrapLines, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 8)
                #if os(iOS)
                .padding(.vertical, 10)
                .frame(minHeight: 44, alignment: .leading)
                #else
                .padding(.vertical, 3)
                #endif
                .background(rowTint)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Line \(lineNum), \(line.kind): \(line.text)")
            .accessibilityHint(onComposeReviewPrompt != nil ? "Double tap to add or edit an inline review comment." : "")

            if let comment = existingComment, !isEditing {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(file.fileName):\(comment.lineNumber)")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(comment.note)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    Spacer()
                    Button("Edit") {
                        activeCommentAnchor = ActiveLineDraft(
                            filePath: comment.filePath,
                            lineNumber: comment.lineNumber,
                            lineKind: comment.lineKind,
                            hunkHeader: comment.hunkHeader,
                            hunkSnippet: comment.hunkSnippet
                        )
                        draftNoteText = comment.note
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #else
                    .controlSize(.small)
                    #endif
                    Button(role: .destructive) {
                        comments.removeValue(forKey: anchorKey)
                    } label: {
                        Image(systemName: "trash")
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                            #endif
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(CantripDiffPalette.removedText(colorScheme))
                    .accessibilityLabel("Delete inline comment")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.10))
            }

            if isEditing, let draft = activeCommentAnchor {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Comment on \(file.fileName):\(draft.lineNumber)")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("Leave a review note for this line…", text: $draftNoteText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...5)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            Spacer()
                            commentEditorButtons(draft: draft, hasExisting: existingComment != nil)
                        }
                        VStack(alignment: .trailing, spacing: 8) {
                            commentEditorButtons(draft: draft, hasExisting: existingComment != nil)
                        }
                    }
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.12))
            }
        }
    }

    @ViewBuilder
    private func revertFileButton(file: CantripTurnDiffFile, alreadyReverted: Bool) -> some View {
        Button {
            triggerRevert(checkpointID: summary.checkpointID, scope: "file", path: file.path, force: false)
        } label: {
            Label(alreadyReverted ? "Reverted" : "Revert File", systemImage: alreadyReverted ? "checkmark.circle" : "arrow.uturn.backward")
                .font(.caption.weight(.semibold))
                #if os(iOS)
                .frame(minHeight: 36)
                #endif
        }
        .buttonStyle(.bordered)
        #if os(macOS)
        .controlSize(.small)
        #endif
        .disabled(isReverting || alreadyReverted)
    }

    @ViewBuilder
    private func commentEditorButtons(draft: ActiveLineDraft, hasExisting: Bool) -> some View {
        if hasExisting {
            Button("Delete", role: .destructive) {
                comments.removeValue(forKey: draft.anchorKey)
                activeCommentAnchor = nil
                draftNoteText = ""
            }
            .buttonStyle(.bordered)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .controlSize(.small)
            #endif
        }
        Button("Cancel") {
            activeCommentAnchor = nil
            draftNoteText = ""
        }
        .buttonStyle(.bordered)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .controlSize(.small)
        #endif
        Button("Save Note") {
            let trimmed = draftNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                comments.removeValue(forKey: draft.anchorKey)
            } else {
                comments[draft.anchorKey] = CantripInlineDiffComment(
                    filePath: draft.filePath,
                    lineNumber: draft.lineNumber,
                    lineKind: draft.lineKind,
                    hunkHeader: draft.hunkHeader,
                    hunkSnippet: draft.hunkSnippet,
                    note: trimmed
                )
            }
            activeCommentAnchor = nil
            draftNoteText = ""
        }
        .buttonStyle(.borderedProminent)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .controlSize(.small)
        #endif
    }

    // MARK: - Banners & Review Footer

    private func conflictResolutionBanner(_ conflict: PendingConflictConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Newer edits exist in \(conflict.conflictingFiles.count) \(conflict.conflictingFiles.count == 1 ? "file" : "files")")
                    .font(.callout.weight(.semibold))
                Spacer()
            }
            Text("Reverting will overwrite newer changes. A pre-revert safety checkpoint will be saved first so you can undo in one tap.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(conflict.conflictingFiles, id: \.self) { filePath in
                        Text("• \(filePath)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxHeight: 110)
            .padding(8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Spacer()
                    conflictActionButtons(conflict)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    conflictActionButtons(conflict)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.15))
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private func conflictActionButtons(_ conflict: PendingConflictConfirmation) -> some View {
        Button("Cancel") {
            pendingConflict = nil
        }
        .buttonStyle(.bordered)
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
        Button("Overwrite & Save Undo", role: .destructive) {
            let target = conflict
            pendingConflict = nil
            triggerRevert(
                checkpointID: target.checkpointID,
                scope: target.scope,
                path: target.filePath,
                force: true
            )
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
    }

    private func revertSuccessBanner(_ banner: RevertBannerState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(CantripDiffPalette.addedText(colorScheme))
            Text(banner.message)
                .font(.caption.weight(.medium))
            Spacer()
            if let undoID = banner.undoCheckpointID {
                Button("Undo Revert") {
                    triggerRevert(checkpointID: undoID, scope: "turn", path: nil, force: false, isUndo: true)
                }
                .buttonStyle(.borderedProminent)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .controlSize(.small)
                #endif
                .disabled(isReverting)
            }
            Button {
                revertBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss revert confirmation")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(CantripDiffPalette.addedRowTint(colorScheme))
    }

    private func errorBanner(_ text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.16))
    }

    private func truncationBanner(_ reason: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.10))
    }

    private var reviewFooterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                reviewFooterSummary
                Spacer()
                reviewFooterActions
            }
            VStack(alignment: .leading, spacing: 8) {
                reviewFooterSummary
                HStack(spacing: 10) {
                    Spacer()
                    reviewFooterActions
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var reviewFooterSummary: some View {
        Label("\(sortedComments.count) inline \(sortedComments.count == 1 ? "comment" : "comments")",
              systemImage: "text.bubble.fill")
            .font(.callout.weight(.semibold))
    }

    @ViewBuilder
    private var reviewFooterActions: some View {
        Button("Clear") {
            comments.removeAll()
            activeCommentAnchor = nil
            draftNoteText = ""
        }
        .buttonStyle(.bordered)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .controlSize(.small)
        #endif

        Button {
            let prompt = CantripInlineDiffComment.formatReviewPrompt(sortedComments)
            if !prompt.isEmpty {
                onComposeReviewPrompt?(prompt)
            }
        } label: {
            Label("Add to Composer", systemImage: "paperplane.fill")
                .font(.callout.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .controlSize(.regular)
        #endif
    }

    private func statusBadgeView(_ badge: String, status: String) -> some View {
        let tint: Color = switch status {
        case "added": CantripDiffPalette.addedText(colorScheme)
        case "deleted": CantripDiffPalette.removedText(colorScheme)
        case "renamed": .orange
        default: Color.accentColor
        }
        return Text(badge)
            .font(.caption2.monospaced().weight(.bold))
            .foregroundStyle(tint)
            .frame(width: 18, height: 18)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    // MARK: - Actions

    private func toggleAllHunks(collapse: Bool) {
        guard let file = selectedFile else { return }
        for hunk in file.hunks {
            let key = "\(file.path)::\(hunk.id)"
            if collapse { collapsedHunks.insert(key) } else { collapsedHunks.remove(key) }
        }
    }

    private func loadDiff(pathFilter: String?) async {
        isLoading = true
        loadError = nil
        do {
            let loaded = try await remote.turnCheckpointDiff(
                sessionID: sessionID,
                checkpointID: summary.checkpointID,
                pathFilter: pathFilter
            )
            diffResponse = loaded
            if selectedFilePath == nil || !loaded.files.contains(where: { $0.path == selectedFilePath }) {
                selectedFilePath = loaded.files.first?.path
            }
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    private func loadSingleFileDiff(path: String) async {
        do {
            let single = try await remote.turnCheckpointDiff(
                sessionID: sessionID,
                checkpointID: summary.checkpointID,
                pathFilter: path
            )
            guard let updatedFile = single.files.first, var existing = diffResponse else { return }
            let mergedFiles = existing.files.map { $0.path == updatedFile.path ? updatedFile : $0 }
            existing = CantripTurnDiffResponse(
                checkpoint: existing.checkpoint,
                files: mergedFiles,
                truncated: existing.truncated,
                truncatedReason: existing.truncatedReason
            )
            diffResponse = existing
        } catch {
            revertError = error.localizedDescription
        }
    }

    private func triggerRevert(
        checkpointID: String,
        scope: String,
        path: String?,
        force: Bool,
        isUndo: Bool = false
    ) {
        isReverting = true
        revertError = nil
        Task {
            do {
                let res = try await remote.revertTurnCheckpoint(
                    sessionID: sessionID,
                    checkpointID: checkpointID,
                    scope: scope,
                    path: path,
                    force: force
                )
                if isUndo {
                    revertedWholeTurn = false
                    revertedPaths.subtract(res.revertedFiles)
                } else if scope == "turn" {
                    revertedWholeTurn = true
                    revertedPaths.formUnion(res.revertedFiles)
                } else {
                    revertedPaths.formUnion(res.revertedFiles)
                }
                let verb = isUndo ? "Restored" : "Reverted"
                let label = res.revertedFiles.count == 1
                    ? "\(verb) \(res.revertedFiles[0])"
                    : "\(verb) \(res.revertedFiles.count) files"
                revertBanner = RevertBannerState(
                    message: label,
                    undoCheckpointID: res.undoCheckpoint?.checkpointID,
                    isUndoAction: isUndo
                )
            } catch let conflict as CantripRevertConflictError {
                pendingConflict = PendingConflictConfirmation(
                    checkpointID: checkpointID,
                    scope: scope,
                    filePath: path,
                    conflictingFiles: conflict.conflictingFiles,
                    message: conflict.message
                )
            } catch {
                revertError = error.localizedDescription
            }
            isReverting = false
        }
    }
}
