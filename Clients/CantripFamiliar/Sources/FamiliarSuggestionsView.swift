import SwiftUI

/// Suggestions from the Mac's Proactive Scout. Nothing on a card runs until Approve; the
/// approved card then stays here with what came of it.
struct FamiliarSuggestionsSection: View {
    @ObservedObject var store: FamiliarStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var expanded: String?

    /// UI tests and screenshots open the first card ("-FamiliarUITestExpandFirst YES").
    private static var expandsFirst: Bool { UserDefaults.standard.bool(forKey: "FamiliarUITestExpandFirst") }

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        VStack(alignment: .leading, spacing: 14) {
            Text(FamiliarDaySentence.waiting(store.suggestions.count))
                .font(FamiliarType.rounded(26, .semibold))
                .foregroundStyle(p.ink)
                .accessibilityAddTraits(.isHeader)
            if store.suggestions.isEmpty {
                emptyState(p)
            } else {
                ForEach(Array(store.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                    FamiliarSuggestionCard(
                        store: store, suggestion: suggestion,
                        expanded: expanded == suggestion.id || (expanded == nil && index == 0 && Self.expandsFirst)
                    ) {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            expanded = expanded == suggestion.id ? "" : suggestion.id
                        }
                    }
                }
            }
            if store.snoozedCount > 0 {
                Label("\(store.snoozedCount) for later", systemImage: "moon.zzz")
                    .font(FamiliarType.rounded(14))
                    .foregroundStyle(p.secondary)
                    .accessibilityIdentifier("familiar.suggestions.later")
            }
            if !store.approvals.isEmpty {
                Text("You said yes to")
                    .font(FamiliarType.rounded(18, .semibold))
                    .foregroundStyle(p.ink)
                    .padding(.top, 8)
                    .accessibilityAddTraits(.isHeader)
                ForEach(store.approvals) { approval in
                    FamiliarApprovalCard(store: store, approval: approval)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.suggestions")
    }

    private func emptyState(_ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.scoutRunning ? "I'm looking around for you…" : "Nothing to suggest right now")
                .font(FamiliarType.rounded(18, .semibold))
                .foregroundStyle(p.ink)
            Text("I read what Cantrip Home can read and bring things here when they're worth your time. Nothing happens until you say yes.")
                .font(FamiliarType.rounded(15))
                .foregroundStyle(p.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await store.runScoutNow() }
            } label: {
                Label("Look now", systemImage: "sparkle.magnifyingglass")
                    .font(FamiliarType.rounded(16, .semibold))
                    .foregroundStyle(p.onAccent)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(p.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.scoutRunning)
            .opacity(store.scoutRunning ? 0.6 : 1)
            .accessibilityIdentifier("familiar.suggestions.scout")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .familiarGlass(cornerRadius: 26, padding: 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.suggestions.empty")
    }
}

/// What Approve will start, in words, so approving is an informed choice.
enum FamiliarSuggestionWording {
    static func willDo(_ action: CantripSuggestionAction) -> String {
        switch action.kind {
        case "ask", "createSpace":
            let prompt = action.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return prompt.isEmpty ? "Familiar starts on this." : "Familiar will: \(prompt)"
        case "runTask": return "Runs the Home task now."
        case "openURL": return "Approve opens \(linkText(action.url)) in your browser. Nothing else happens."
        case "openSpace": return "Opens a Space in Cantrip Agent."
        default: return action.label
        }
    }

    /// Host and path, so a look-alike link can't hide behind a familiar host name.
    static func linkText(_ raw: String?) -> String {
        guard let raw, let url = URL(string: raw), let host = url.host() else { return "a link" }
        let path = url.path() == "/" ? "" : url.path()
        return host + path
    }

    static func isEditable(_ action: CantripSuggestionAction) -> Bool {
        action.kind == "ask" || action.kind == "createSpace"
    }
}

/// One suggestion. Closed, it shows what happened and what a yes starts; open, it reads in three
/// parts: what I noticed, why it matters today, and what happens if you say yes.
private struct FamiliarSuggestionCard: View {
    @ObservedObject var store: FamiliarStore
    let suggestion: CantripSuggestion
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    /// Lines of "if you say yes" before "Show all", so the actions stay in view.
    static let willDoLines = 5

    private var busy: Bool { store.busySuggestionIDs.contains(suggestion.id) }
    private var willDo: String { FamiliarRedaction.redact(FamiliarSuggestionWording.willDo(suggestion.action)) }
    private var summary: AttributedString { FamiliarLinkedText.attributed(FamiliarRedaction.redact(suggestion.summary)) }
    private var whyNow: AttributedString? {
        guard let why = suggestion.whyNow?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty else { return nil }
        return FamiliarLinkedText.attributed(FamiliarRedaction.redact(why))
    }

    private var categoryName: String {
        switch suggestion.category {
        case "schedule": return "Schedule"
        case "finance": return "Money"
        case "travel": return "Travel"
        case "message": return "Messages"
        case "space": return "Project"
        case "task": return "Task"
        default: return "Idea"
        }
    }

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        let tint = suggestion.isHighUrgency ? p.attention : (suggestion.category == "finance" ? p.good : p.calm)
        VStack(alignment: .leading, spacing: 14) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 12) {
                    FamiliarGlyph(symbol: suggestion.categorySymbol, tint: tint, size: 42)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(categoryName).foregroundStyle(tint)
                            if suggestion.isHighUrgency { Text("· Time-sensitive").foregroundStyle(p.attention) }
                            if suggestion.isPrivate {
                                Label("Private", systemImage: "lock.fill").labelStyle(.iconOnly)
                                    .font(.system(size: 11)).foregroundStyle(p.secondary)
                            }
                        }
                        .font(FamiliarType.rounded(13, .semibold))
                        Text(FamiliarRedaction.redact(suggestion.title))
                            .font(FamiliarType.rounded(20, .semibold)).foregroundStyle(p.ink)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !expanded {
                            Text(summary).font(FamiliarType.rounded(15)).foregroundStyle(p.secondary)
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(p.secondary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "Shows less" : "Shows what I noticed and why it matters today")

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    part("eye", "Here's what I noticed", tint) { Text(summary).tint(p.calm) }
                    if let whyNow { part("clock", "Why it matters today", p.attention) { Text(whyNow).tint(p.calm) } }
                }
                .transition(.asymmetric(insertion: .scale(scale: 0.97, anchor: .top).combined(with: .opacity), removal: .opacity))
            }
            part("hand.thumbsup", "If you say yes", p.good) {
                VStack(alignment: .leading, spacing: 4) {
                    FamiliarWillDoText(text: willDo, lines: expanded ? Self.willDoLines : 2, color: p.ink, more: p.accent)
                    if expanded {
                        Text("Anything that sends, pays or books still checks with you.")
                            .font(FamiliarType.rounded(13)).foregroundStyle(p.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("What approving starts: \(FamiliarSuggestionWording.willDo(suggestion.action))")
            .accessibilityIdentifier("familiar.suggestion.willDo")

            actions(p)
        }
        .familiarGlass(cornerRadius: 28, padding: 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.suggestion.\(suggestion.topicKey)")
    }

    private func actions(_ p: FamiliarPalette) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await store.approveSuggestion(suggestion) }
            } label: {
                Group { if busy { ProgressView().tint(p.onAccent) } else { Text("Yes, do it") } }
                    .font(FamiliarType.rounded(16, .semibold)).foregroundStyle(p.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(p.accent, in: Capsule())
            }
            .accessibilityLabel("Approve")
            .accessibilityIdentifier("familiar.suggestion.approve")

            Button { store.editingSuggestion = suggestion } label: { round("pencil", p) }
                .accessibilityLabel("Edit")
                .accessibilityIdentifier("familiar.suggestion.edit")

            Menu {
                Button("In 3 hours", systemImage: "clock") { Task { await store.snoozeSuggestion(suggestion, hours: 3) } }
                Button("Tomorrow", systemImage: "sunrise") { Task { await store.snoozeSuggestion(suggestion, hours: 18) } }
                Button("Next week", systemImage: "calendar") { Task { await store.snoozeSuggestion(suggestion, hours: 24 * 7) } }
            } label: { round("moon.zzz", p) }
                .accessibilityLabel("Later")
                .accessibilityIdentifier("familiar.suggestion.later")

            Menu {
                Button("Dismiss", systemImage: "xmark") { Task { await store.dismissSuggestion(suggestion, muteTopic: false) } }
                Button("Never suggest this", systemImage: "bell.slash", role: .destructive) {
                    Task { await store.dismissSuggestion(suggestion, muteTopic: true) }
                }
            } label: { round("xmark", p) } primaryAction: {
                Task { await store.dismissSuggestion(suggestion, muteTopic: false) }
            }
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("familiar.suggestion.dismiss")
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func part<C: View>(_ symbol: String, _ label: String, _ tint: Color, @ViewBuilder _ content: () -> C) -> some View {
        let p = FamiliarPalette.of(colorScheme)
        return HStack(alignment: .top, spacing: 10) {
            FamiliarGlyph(symbol: symbol, tint: tint, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(FamiliarType.rounded(13, .semibold)).foregroundStyle(p.secondary)
                content().font(FamiliarType.rounded(16)).foregroundStyle(p.ink).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func round(_ symbol: String, _ p: FamiliarPalette) -> some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(p.ink)
            .frame(width: 46, height: 46).background(p.ink.opacity(0.08), in: Circle())
            .contentShape(Circle())
    }
}

/// What Approve starts, clamped with "Show all" (the full text is one tap away and VoiceOver reads it all).
struct FamiliarWillDoText: View {
    let text: String
    let lines: Int
    let color: Color
    let more: Color
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(FamiliarType.rounded(16)).foregroundStyle(color)
                .lineLimit(showsAll ? nil : lines)
                .fixedSize(horizontal: false, vertical: true)
            if text.count > lines * 44 {
                Button(showsAll ? "Show less" : "Show all") { showsAll.toggle() }
                    .font(FamiliarType.rounded(14, .semibold))
                    .foregroundStyle(more)
                    .frame(minHeight: 32)
                    .buttonStyle(.plain)
            }
        }
    }
}

/// An approved suggestion and its outcome: the companion's reply or the task run's result.
private struct FamiliarApprovalCard: View {
    @ObservedObject var store: FamiliarStore
    let approval: FamiliarApproval
    @State private var showsWholeOutcome = false
    @Environment(\.colorScheme) private var colorScheme

    private func status(_ p: FamiliarPalette) -> (text: String, symbol: String, color: Color) {
        switch approval.state {
        case .queued: return ("Waiting to start", "clock", p.secondary)
        case .working: return ("Working on it", "ellipsis.circle", p.calm)
        case .done: return ("Done", "checkmark.circle.fill", p.good)
        case .failed: return ("Didn't finish", "exclamationmark.triangle.fill", p.attention)
        case .opened: return ("Opened", "arrow.up.forward.circle", p.secondary)
        }
    }

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        let s = status(p)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: s.symbol).foregroundStyle(s.color)
                Text(s.text).font(FamiliarType.rounded(13, .semibold)).foregroundStyle(s.color)
                if approval.state == .queued || approval.state == .working { ProgressView().controlSize(.mini) }
                Spacer()
                Text(approval.approvedAt, style: .relative)
                    .font(FamiliarType.rounded(12))
                    .foregroundStyle(p.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("familiar.approval.state")
            Text(FamiliarRedaction.redact(approval.title))
                .font(FamiliarType.rounded(16, .semibold))
                .foregroundStyle(p.ink)
            if approval.edited {
                Text("You edited this before saying yes.")
                    .font(FamiliarType.rounded(12))
                    .foregroundStyle(p.secondary)
            }
            if let outcome = approval.outcome, !outcome.isEmpty {
                let folded = FamiliarApprovalOutcome.folded(outcome)
                Text(FamiliarLinkedText.attributed(showsWholeOutcome ? outcome : folded))
                    .font(FamiliarType.rounded(14))
                    .foregroundStyle(p.ink.opacity(0.9))
                    .tint(p.calm)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("familiar.approval.outcome")
                if folded != outcome {
                    Button(showsWholeOutcome ? "Show less" : "Show all") { showsWholeOutcome.toggle() }
                        .font(FamiliarType.rounded(14, .semibold))
                        .foregroundStyle(p.accent)
                        .frame(minHeight: 32)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("familiar.approval.showAll")
                }
            }
            HStack(spacing: 12) {
                if approval.kind == "ask" || approval.kind == "createSpace" {
                    Button("Open in Companion") { store.openCompanion() }
                        .font(FamiliarType.rounded(14, .semibold))
                        .foregroundStyle(p.accent)
                        .accessibilityIdentifier("familiar.approval.open")
                }
                Spacer()
                if approval.state != .queued && approval.state != .working {
                    Button("Clear") { store.clearApproval(approval.id) }
                        .font(FamiliarType.rounded(14))
                        .foregroundStyle(p.secondary)
                }
            }
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.approval.\(approval.id)")
    }
}

/// Edit before approving: change what Familiar will do, then approve that.
struct FamiliarSuggestionEditSheet: View {
    @ObservedObject var store: FamiliarStore
    let suggestion: CantripSuggestion
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(store: FamiliarStore, suggestion: CantripSuggestion) {
        self.store = store
        self.suggestion = suggestion
        _text = State(initialValue: suggestion.action.prompt ?? "")
    }

    private var editable: Bool { FamiliarSuggestionWording.isEditable(suggestion.action) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(FamiliarRedaction.redact(suggestion.title)).font(.headline)
                    Text(FamiliarRedaction.redact(suggestion.summary)).font(.subheadline).foregroundStyle(.secondary)
                }
                if editable {
                    Section {
                        TextEditor(text: $text)
                            .frame(minHeight: 160)
                            .accessibilityIdentifier("familiar.edit.prompt")
                    } header: {
                        Text("What Familiar will do")
                    } footer: {
                        Text(store.supportsEditedApproval
                             ? "Approve runs your version. Sending, buying or booking still asks you first."
                             : "Update Cantrip on your Mac to approve an edited version here. Until then, send it to the companion yourself.")
                    }
                } else {
                    Section {
                        Text(FamiliarSuggestionWording.willDo(suggestion.action))
                    } footer: {
                        Text("This suggestion doesn't take a prompt. Ask the companion for something different instead.")
                    }
                }
            }
            .navigationTitle("Edit suggestion")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editable && store.supportsEditedApproval {
                        Button("Approve") {
                            let edited = text
                            dismiss()
                            Task { await store.approveSuggestion(suggestion, editedPrompt: edited) }
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("familiar.edit.approve")
                    } else {
                        Button("Ask companion") {
                            let prompt = editable ? text : "About the suggestion “\(suggestion.title)”: "
                            dismiss()
                            store.askFamiliarInChat(prompt)
                        }
                        .accessibilityIdentifier("familiar.edit.ask")
                    }
                }
            }
        }
    }
}

enum FamiliarLinkedText {
    static func attributed(_ text: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        var result = parsed

        var offset = 0
        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            let length = slice.count
            if run.link != nil {
                let start = result.characters.index(result.startIndex, offsetBy: offset)
                let end = result.characters.index(start, offsetBy: length)
                result[start..<end].underlineStyle = .single
            } else {
                for item in CantripRichText.detectedWebLinks(in: slice) {
                    guard let range = Range(item.range, in: slice) else { continue }
                    let localStart = slice.distance(from: slice.startIndex, to: range.lowerBound)
                    let localLength = slice.distance(from: range.lowerBound, to: range.upperBound)
                    let start = result.characters.index(result.startIndex, offsetBy: offset + localStart)
                    let end = result.characters.index(start, offsetBy: localLength)
                    result[start..<end].link = item.url
                    result[start..<end].underlineStyle = .single
                }
            }
            offset += length
        }
        return result
    }
}
