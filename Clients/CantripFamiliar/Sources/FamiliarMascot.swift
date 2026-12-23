import SwiftUI

/// The mascot set in Cantrip, as the companion outside a call: on the home screen, above the chat
/// and in an empty one. Its pose follows the conversation; the text beside it says the same, so it's
/// hidden from VoiceOver. Reduce Motion, Low Power Mode and an inactive scene hold it still.
struct FamiliarMascot: View {
    let mood: CantripMascotMood
    let size: CGFloat
    /// False while its page is covered (the chat stays mounted under the home screen, and both under
    /// a call): it then draws one frame and costs nothing.
    var isLive = true
    /// Private Local conversations never show a custom pack from the Mac.
    var isLocalPrivate = false
    @AppStorage(CantripMascotOutfit.storageKey) private var outfit: CantripMascotOutfit = .luma
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        CantripMascotView(
            mood: mood, outfit: outfit, size: size * 0.9, frameTime: isLive ? nil : 1,
            isLocalPrivate: isLocalPrivate, showsBackground: false, framesPerSecond: mood.isBusy ? 20 : 12
        )
        .frame(width: size, height: size)
        .background(FamiliarPalette.of(scheme).accent.opacity(0.14), in: Circle())
        .accessibilityHidden(true)
    }
}

extension FamiliarMascot {
    /// The companion's own mascot, posed for the open conversation.
    @MainActor
    init(remote: CantripRemoteModel, size: CGFloat, isLive: Bool = true) {
        let session = remote.selectedSession
        self.init(
            mood: Self.mood(session: session, isConnected: remote.isConnected,
                            hasError: remote.detailError != nil || remote.errorMessage != nil),
            size: size, isLive: isLive, isLocalPrivate: session?.isLocalPrivate == true)
    }

    static func mood(session: CantripRemoteSession?, isConnected: Bool, hasError: Bool) -> CantripMascotMood {
        .resolve(
            isConnected: isConnected,
            isWorking: session?.isStreaming == true,
            activity: .current(status: session?.status, transcript: session?.transcript ?? []),
            isListening: false, isSpeaking: false,
            needsInput: (session?.pendingInputCount ?? 0) > 0,
            hasProblem: hasError || session?.transcript.last?.role == "error")
    }
}
