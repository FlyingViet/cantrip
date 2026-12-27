import SwiftUI

/// Everything that waits for the user on this Mac, first in the Inspector's Live pane: the same
/// cards and buttons as in the transcript, so none has to be found by scrolling a chat.
struct CantripApprovalsSection: View {
    @ObservedObject var remote: CantripRemoteModel
    var saysWhenEmpty = false
    /// Opens a tab in this window; nil hides Open Tab on child tab and handoff cards.
    var onOpenTab: ((String) -> Void)?
    @State private var secureInput: CantripWaitingPrompt?
    /// Why the last answer didn't arrive, by prompt.
    @State private var failures: [String: String] = [:]

    var body: some View {
        let cards = remote.shownApprovals, prompts = remote.openPrompts, open = remote.openApprovals.count + prompts.count
        if !cards.isEmpty || !prompts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("WAITING FOR YOU")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if open > 0 {
                        Text("\(open)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                    }
                }
                // What stops work comes first.
                ForEach(prompts.filter(\.isInput)) { row($0) }
                ForEach(cards) { card in
                    VStack(alignment: .leading, spacing: 4) {
                        origin(card.originTitle)
                        CantripActionBrokerCardView(card: card, remote: remote)
                    }
                    .background {
                        GeometryReader { area in
                            Color.clear.preference(key: CantripApprovalTops.self,
                                                   value: [card.id: area.frame(in: .named(CantripApprovalTops.space)).minY])
                        }
                    }
                }
                ForEach(prompts.filter { !$0.isInput }) { row($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inspector.approvals")
            .sheet(item: $secureInput) { prompt in
                CantripInputRequestsView(model: remote, sessionID: prompt.sessionID, title: prompt.originTitle)
            }
        } else if saysWhenEmpty {
            Text("Nothing is waiting for you.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func origin(_ title: String?) -> some View {
        if let title, !title.isEmpty {
            Text(verbatim: "From \(title)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func row(_ prompt: CantripWaitingPrompt) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            origin(prompt.originTitle)
            switch prompt.content {
            case .input(let request) where request.kind == "secret":
                CantripSecureInputButton { secureInput = prompt }
            case .input(let request):
                CantripInputCard(request: request, busy: remote.isMutating, sessionID: prompt.sessionID, remote: remote) { answer in
                    Task {
                        let accepted = await remote.answer(prompt, request, answer)
                        failures[prompt.id] = accepted ? nil : remote.errorMessage ?? "Your answer could not be delivered. Nothing was retried."
                    }
                }
            case .child(let child):
                CantripChildTabCard(child: child, parentID: prompt.sessionID, remote: remote, onOpenTab: onOpenTab)
                    .modifier(CantripWaitingCardFrame())
            case .muse(let card):
                CantripMuseRequestCard(card: card, remote: remote)
            case .handoff(let result):
                CantripHandoffResultCard(result: result, onOpenTab: onOpenTab)
            }
            if let failure = failures[prompt.id] {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector.prompt.\(prompt.id)")
    }
}

/// A child tab's card has no frame of its own in the transcript; between other cards it needs one.
private struct CantripWaitingCardFrame: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(12)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }
}

/// Where each card starts in its pane, to scroll to the one asked for.
private struct CantripApprovalTops: PreferenceKey {
    static let space = "approvals"
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue()) { $1 } }
}

/// A pane's scroll view that brings the card asked for (a notification, a child tab) into view.
struct CantripApprovalsScroll<Content: View>: View {
    @ObservedObject var remote: CantripRemoteModel
    @ViewBuilder var content: Content
    @State private var position = ScrollPosition()
    @State private var tops: [String: CGFloat] = [:]

    var body: some View {
        ScrollView { content.coordinateSpace(.named(CantripApprovalTops.space)) }
            .scrollPosition($position)
            .onPreferenceChange(CantripApprovalTops.self) { tops = $0 }
            // Asked for again, or the cards moved: a sheet appears before they have their places.
            .onChange(of: [remote.approvalFocus.flatMap { tops[$0] }], initial: true) { _, _ in reveal() }
            .onChange(of: remote.approvalRequest) { _, _ in reveal() }
    }

    private func reveal() {
        guard let id = remote.approvalFocus, let top = tops[id] else { return }
        position.scrollTo(y: max(0, top - 8))
    }
}

/// Opens the window's Live pane when an approval is asked for, also if that was before it appeared.
struct CantripApprovalOpener: ViewModifier {
    @ObservedObject var remote: CantripRemoteModel
    let open: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: remote.approvalRequest, initial: true) { _, request in
            guard request != nil else { return }
            // After the sheets a notification closes.
            DispatchQueue.main.async {
                remote.approvalRequest = nil
                open()
            }
        }
    }
}

/// How many things wait for you, on the button that opens the Inspector. Nothing at zero.
struct CantripInspectorCountBadge: View {
    let count: Int
    var inline = false

    static func spoken(_ count: Int) -> String { count > 0 ? "\(count) waiting for you" : "" }

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 10, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.black)
                .padding(.horizontal, 4)
                .frame(minWidth: 15, minHeight: 15)
                .background(CantripHomeTheme.workingAmber, in: Capsule())
                .fixedSize()
                .offset(x: inline ? 0 : 7, y: inline ? 0 : -7)
                .accessibilityHidden(true)
        }
    }
}

#if DEBUG
#Preview("Live: a question, a permission ask and a child tab") {
    let remote = CantripRemoteModel(), expires = Date().timeIntervalSince1970 + 600
    let ask = { (kind: String, title: String, choices: [String]) in
        CantripInputRequest(id: UUID(), kind: kind, source: "Agent", title: title, detail: "", choices: choices, allowsFreeform: false,
                            url: nil, code: nil, expiresAt: expires)
    }
    let child = CantripRemoteChildResult(id: "child", title: "Fix the build", prompt: "Fix the build", state: .finished, statusLine: "Finished",
                                         summary: "The build is fixed.", replies: [], files: [], branch: "child/fix-the-build", actions: ["open", "retry", "discard"])
    let _ = remote.openPrompts = [
        CantripWaitingPrompt(id: "question", sessionID: "tab", originTitle: "Sample tab", content: .input(ask("question", "Which color?", ["Blue", "Red"]))),
        CantripWaitingPrompt(id: "permission", sessionID: "tab", originTitle: "Sample tab", content: .input(ask("approval", "Run make test?", []))),
        CantripWaitingPrompt(id: "child", sessionID: "tab", originTitle: "Sample tab", content: .child(child)),
    ]
    ScrollView { CantripApprovalsSection(remote: remote).padding() }
}
#endif
