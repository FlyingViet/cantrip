import Foundation

extension SessionTabTests {
    /// Mac panel Reasoning & Steps: tool input/output stays behind each step's Details, and the
    /// activity Inspector opens on the newest step, follows streaming, stops when scrolled up, and
    /// "Jump to latest" re-pins. Same cases as the client's CantripActivityFollowScrollTests.
    static func testLauncherFollowScroll() throws {
        precondition(LauncherStepDetailPolicy.collapsesByDefault(.step))
        precondition(LauncherStepDetailPolicy.collapsesByDefault(.build))
        for kind: TurnActivityEvent.Kind in [.reasoning, .consultation, .subagent, .note] {
            precondition(!LauncherStepDetailPolicy.collapsesByDefault(kind), "\(kind) keeps its text visible")
        }
        precondition(LauncherStepDetailPolicy.errorSummary("Compiling\nmain.swift:3: error: missing return\n1 error generated.\n") == "1 error generated.")
        precondition(LauncherStepDetailPolicy.errorSummary(nil, "{\n  fatal: not a git repository\n}") == "fatal: not a git repository")
        precondition(LauncherStepDetailPolicy.errorSummary("a\nb\n") == "b")
        precondition(LauncherStepDetailPolicy.errorSummary(String(repeating: "x", count: 400) + " error")?.count == 160)

        var follow = LauncherScrollFollowState()
        precondition(follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 1_800), "opens on the newest step")
        precondition(!follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 0))
        precondition(follow.geometryChanged(contentHeight: 2_600, distanceFromBottom: 200), "follows new steps")
        _ = follow.geometryChanged(contentHeight: 2_600, distanceFromBottom: 0)
        follow.setUserScrolling(true)
        _ = follow.geometryChanged(contentHeight: 2_650, distanceFromBottom: 700)
        follow.setUserScrolling(false)
        precondition(follow.showsJumpToLatest, "scrolling up stops following")
        precondition(!follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 1_050), "keeps the reader's place")
        precondition(follow.jumpToLatest() && follow.isFollowing && !follow.showsJumpToLatest)
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        follow.noteUserLayoutChange()
        precondition(!follow.geometryChanged(contentHeight: 3_400, distanceFromBottom: 400), "opening details never jumps")
        follow.reset()
        precondition(follow.isFollowing)
        _ = follow.geometryChanged(contentHeight: 1_723, distanceFromBottom: 0, offsetY: 1_215)
        precondition(!follow.geometryChanged(contentHeight: 1_711, distanceFromBottom: 1_203, offsetY: 0) && !follow.isFollowing,
                     "non-drag upward scroll stops following even when lazy rows re-measure")
        precondition(!follow.geometryChanged(contentHeight: 2_203, distanceFromBottom: 0, offsetY: 1_695) && follow.isFollowing,
                     "non-drag scroll back to bottom re-pins")
        print("Launcher Reasoning & Steps follow-scroll tests passed")
    }
}
