import Foundation

/// What a tab's row in a sidebar shows, worked out from its session once per pass.
///
/// A sidebar is redrawn on every poll, and a row that takes the whole session looks different
/// each time (a freshly decoded session never shares storage with the last one), so its body
/// ran every time. A row that takes this instead is `Equatable` on exactly what it draws and
/// says: its body runs when one of these changes, and at most once a minute for the spoken age.
struct CantripTabRowContent: Equatable {
    let id: String
    let title: String
    let indicator: CantripTabStatusIndicator.Kind
    let isChildTab: Bool
    /// "stacked on <X>" when this child tab is stacked on an unfinished lower child tab.
    let stackedBadge: String?
    let isLocalPrivate: Bool
    let isStreaming: Bool
    let backgroundTaskCount: Int
    let lastActivityDate: Date?
    /// The second line: live status, the wait it is on, or the latest reply's outcome.
    let detail: CantripTabRowText.Detail?
    /// The pointer's tooltip on the Mac: the parent for a child tab, else the detail, else the title.
    let help: String
    let accessibilityLabel: String
    /// State, latest line and age as VoiceOver reads them; the age is as of `now`.
    let accessibilityValue: String

    init(_ session: CantripRemoteSession, now: Date = Date()) {
        id = session.id
        title = session.title
        indicator = CantripTabStatusIndicator.Kind(session)
        isChildTab = session.isChildTab
        let stacked = CantripChildTabText.stackedLabel(session.child?.stackedOnTitle)
        stackedBadge = stacked
        isLocalPrivate = session.isLocalPrivate == true
        isStreaming = session.isStreaming
        backgroundTaskCount = session.backgroundTaskCount ?? 0
        lastActivityDate = session.lastActivityDate
        let detail = CantripTabRowText.detail(for: session, now: now)
        self.detail = detail
        help = session.child.map {
            "Child tab of \($0.parentTitle)"
                + (stacked.map { " · \($0)" } ?? "")
                + " · \($0.statusLine)"
        } ?? detail?.text ?? session.title
        accessibilityLabel = CantripSessionPicker.accessibilityTitle(for: session)
        accessibilityValue = session.tabRowAccessibilityValue(detail: detail, now: now)
    }
}
