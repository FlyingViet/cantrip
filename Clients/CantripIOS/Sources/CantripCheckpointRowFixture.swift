#if DEBUG
import SwiftUI

/// Debug-only reply holding context checkpoints, for checking their collapsed and expanded rows on a
/// leased simulator (`Scripts/cantrip-verify run ios-reply-checkpoints-collapsed` / `-expanded`)
/// without real user data: `-CantripUITestCheckpointRows <case>`.
enum CantripCheckpointRowFixture: String, CaseIterable {
    case collapsed
    case expanded

    static var current: CantripCheckpointRowFixture? {
        UserDefaults.standard.string(forKey: "CantripUITestCheckpointRows").flatMap(Self.init(rawValue:))
    }

    static let checkpoint = """
    ```cantrip-checkpoint
    Goal: run every step of the sweep and report the totals; never restart the host
    State: steps 1 to 24 are done and verified; the results table is half filled
    Evidence: every step so far printed ok; partial totals are in results.txt
    Open waits: "Nightly sweep finishes" is still running; read its log when it ends
    Next steps: run step 25, then fill the rest of the table and report
    ```
    """
    static let finished = "The first half of the sweep is done, so I'm saving where I am.\n\n\(checkpoint)\n\n"
        + "Steps 25 to 45 passed too. The totals are in `results.txt`, and no step needed a second run."
    /// The next checkpoint while the agent is still writing it.
    static let writing = "Saving where I am again.\n\n```cantrip-checkpoint\nGoal: run every step of the sweep"
}

struct CantripCheckpointRowFixtureScreen: View {
    let fixture: CantripCheckpointRowFixture
    @ObservedObject var remote: CantripRemoteModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Run all 45 steps of the sweep and report the totals.")
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                ChatAssistantText(text: CantripCheckpointRowFixture.finished, images: [], remote: remote, messageID: nil)
                Divider()
                ChatAssistantText(text: CantripCheckpointRowFixture.writing, images: [], remote: remote, messageID: nil,
                                  streaming: true, checkpointsBefore: 1)
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .top) {
            Text("Sweep")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.bar)
        }
        .background(Color(red: 0.11, green: 0.11, blue: 0.12).ignoresSafeArea())
        .environment(\.replyCheckpointsExpanded, fixture == .expanded)
    }
}
#endif
