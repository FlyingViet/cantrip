import SwiftUI

/// The chat's transcript as a view of its own, so the rest of the chat view's state doesn't
/// rebuild it. The composer's text is `@State` on the chat view: without this, every keystroke
/// re-ran the chat view's body and with it the whole transcript build.
///
/// The transcript is rebuilt when either model it observes publishes, or when `inputs` changes.
/// `inputs` must hold every value `content` shows that comes from the chat view itself (its
/// `@State`, `@AppStorage`, `@Environment`, plain properties and other observed objects).
/// `content` is not compared: it is the chat view's own builder, and an older copy of it reads
/// the same models and the same state storage, so what it draws from `inputs` is all that can
/// differ. Actions inside it may use anything; they run later, against live state.
///
/// Use with `.equatable()`.
struct ChatTranscriptIsland<Inputs: Equatable, Content: View>: View, Equatable {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var vm: ChatViewModel
    let inputs: Inputs
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs && lhs.remote === rhs.remote && lhs.vm === rhs.vm
    }

    var body: some View { content() }
}
