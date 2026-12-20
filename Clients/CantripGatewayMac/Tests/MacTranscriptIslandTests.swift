import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Hermes

/// The transcript is its own view (`ChatTranscriptIsland`): typing in the composer re-runs the
/// chat view's body, not the transcript build. The models and the transcript's own inputs still
/// rebuild it.
@MainActor
private final class IslandHost: ObservableObject {
    /// The composer's text: state of the chat view that the transcript doesn't show.
    @Published var typed = ""
    /// A value the transcript does show, as the chat views pass in `inputs`.
    @Published var shown = 1
    var parentBodies = 0
    var transcriptBuilds = 0
}

private struct IslandHarness: View {
    @ObservedObject var host: IslandHost
    let remote: CantripRemoteModel
    let vm: ChatViewModel

    var body: some View {
        let _ = { host.parentBodies += 1 }()
        VStack {
            ChatTranscriptIsland(remote: remote, vm: vm, inputs: host.shown) {
                let _ = { host.transcriptBuilds += 1 }()
                Text("\(vm.turns.count) turns, input \(host.shown)")
            }
            .equatable()
            Text(host.typed)
        }
        .frame(width: 320, height: 200)
    }
}

@MainActor
final class MacTranscriptIslandTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window?.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testTypingRebuildsTheChatViewButNotTheTranscript() {
        let host = IslandHost()
        let remote = CantripRemoteModel(urlSession: URLSession(configuration: .ephemeral))
        let vm = ChatViewModel(env: HermesEnv(), remote: remote, voice: VoiceController())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: IslandHarness(host: host, remote: remote, vm: vm))
        window.orderFront(nil)
        self.window = window
        settle(1.5)
        XCTAssertGreaterThan(host.transcriptBuilds, 0)
        // SwiftUI lets the first update after a view appears through; from then on it compares.
        host.typed = "E"
        settle()

        // The models may still publish on their own as they start up; only those may rebuild it.
        var modelChanges = 0
        let watchRemote = remote.objectWillChange.sink { _ in modelChanges += 1 }
        let watchVM = vm.objectWillChange.sink { _ in modelChanges += 1 }
        defer { watchRemote.cancel(); watchVM.cancel() }

        var builds = host.transcriptBuilds
        var bodies = host.parentBodies
        let keystrokes = (2...13).map { String(repeating: "e", count: $0) }
        for text in keystrokes {
            host.typed = text
            settle(0.1)
        }
        XCTAssertGreaterThanOrEqual(host.parentBodies, bodies + keystrokes.count,
                                    "Each keystroke re-runs the chat view")
        XCTAssertLessThanOrEqual(host.transcriptBuilds - builds, modelChanges,
                                 "No keystroke rebuilds the transcript")
        XCTAssertLessThan(modelChanges, keystrokes.count / 2, "The models were quiet enough to tell")

        host.shown = 2
        settle()
        XCTAssertGreaterThan(host.transcriptBuilds, builds, "A value the transcript shows rebuilds it")

        builds = host.transcriptBuilds
        vm.turns.append(ChatTurn(role: .assistant, text: "Example reply"))
        settle()
        XCTAssertGreaterThan(host.transcriptBuilds, builds, "A new turn rebuilds it")

        builds = host.transcriptBuilds
        bodies = host.parentBodies
        remote.usageIdentity = UUID()
        settle()
        XCTAssertGreaterThan(host.transcriptBuilds, builds, "A change in the remote model rebuilds it")
        XCTAssertEqual(host.parentBodies, bodies, "…without the chat view having to")

        // And typing after those changes still leaves it alone.
        builds = host.transcriptBuilds
        modelChanges = 0
        for text in ["a", "ab", "abc", "abcd"] {
            host.typed = text
            settle(0.1)
        }
        XCTAssertLessThanOrEqual(host.transcriptBuilds - builds, modelChanges)
    }
}
