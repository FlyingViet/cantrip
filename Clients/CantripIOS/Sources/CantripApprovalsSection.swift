import SwiftUI

/// Every approval waiting on this Mac, first in the Inspector's Live pane: the same cards and
/// buttons as in the transcript, so none has to be found by scrolling a chat.
struct CantripApprovalsSection: View {
    @ObservedObject var remote: CantripRemoteModel
    var saysWhenEmpty = false

    var body: some View {
        let cards = remote.shownApprovals, open = remote.openApprovals.count
        if !cards.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("WAITING FOR YOUR APPROVAL")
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
                ForEach(cards) { card in
                    VStack(alignment: .leading, spacing: 4) {
                        if let origin = card.originTitle, !origin.isEmpty {
                            Text(verbatim: "From \(origin)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        CantripActionBrokerCardView(card: card, remote: remote)
                    }
                    .background {
                        GeometryReader { area in
                            Color.clear.preference(key: CantripApprovalTops.self,
                                                   value: [card.id: area.frame(in: .named(CantripApprovalTops.space)).minY])
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inspector.approvals")
        } else if saysWhenEmpty {
            Text("Nothing is waiting for your approval.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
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
