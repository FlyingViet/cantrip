#if DEBUG
import SwiftUI

/// Debug-only Home chat excerpt for checking a handoff's result card on a leased simulator
/// (`Scripts/cantrip-verify run ios-handoff-resumed-working` / `-done`) and in the Mac Home
/// window's render test, without real user data: `-CantripUITestHandoffCard <case>`.
enum CantripHandoffCardFixture: String, CaseIterable {
    /// The run failed and nothing resumed it.
    case failed
    /// The tab resumed it after the failure and is working again.
    case resumed
    /// The resumed run finished and met Done when.
    case done
    /// The resumed run failed too.
    case failedAgain

    static var current: CantripHandoffCardFixture? {
        UserDefaults.standard.string(forKey: "CantripUITestHandoffCard").flatMap(Self.init(rawValue:))
    }

    static let firstError = "All configured backends failed:\n1. Claude Code · opus: You've hit your 5-hour limit · resets 1pm\n"
        + "2. Antigravity · Claude Opus 5.5 (High): No response for 15 minutes — request cancelled."

    /// The card the Mac would send in this state: started two hours ago, failed 15 minutes ago and
    /// (unless it never was) resumed a minute ago.
    func result(now: Date = Date()) -> CantripRemoteHandoffResult {
        let time = now.timeIntervalSince1970
        let failedAt = time - 900, resumedAt = time - 60
        let state: CantripRemoteHandoffResult.State, detail: String, finishedAt: TimeInterval?
        switch self {
        case .failed: (state, detail, finishedAt) = (.failed, Self.firstError, failedAt)
        case .resumed: (state, detail, finishedAt) = (.working, "", nil)
        case .done:
            (state, detail, finishedAt) = (.completed, "Rewrote the commit message without the trailer and merged the child into main. "
                + "make check passes.\n\nChecked against Done when: met.", time)
        case .failedAgain:
            (state, detail, finishedAt) = (.failed, "Antigravity · Claude Opus 5.5 (High): No response for 15 minutes — request cancelled.", time)
        }
        var card = CantripRemoteHandoffResult(
            delegationID: "60000000-0000-0000-0000-000000000201", tabID: "60000000-0000-0000-0000-000000000202",
            tabTitle: "Strip trailer, merge child", summary: "Fix the child tab's rejected commit message and merge it",
            state: state, detail: detail, startedAt: time - 7_200, finishedAt: finishedAt, updatedAt: finishedAt ?? resumedAt
        )
        if self != .failed {
            card.history = [.init(at: failedAt, event: "failed"), .init(at: resumedAt, event: "resumed")]
        }
        return card
    }
}

/// The handoff's request, Home's reply and the handoff's one result card, as Home's chat shows them.
struct CantripHandoffCardFixtureScreen: View {
    let fixture: CantripHandoffCardFixture
    var now = Date()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Fix the child tab's rejected commit message and merge it.")
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text("The Cantrip tab is taking it in a child tab.")
                    .font(.callout)
                CantripHandoffResultCard(result: fixture.result(now: now), onOpenTab: { _ in })
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .top) {
            Text("Cantrip Home")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.bar)
        }
        .background(Color(red: 0.11, green: 0.11, blue: 0.12).ignoresSafeArea())
        .accessibilityIdentifier("handoff.card.fixture.\(fixture.rawValue)")
    }
}
#endif
