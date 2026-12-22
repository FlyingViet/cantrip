import SwiftUI

/// What a live call is doing, as the mascot shows it.
enum DuplexVoicePresence: Equatable, CaseIterable {
    case listening
    case thinking
    case speaking
    /// The microphone is off. The mascot dozes until it's back on.
    case muted
    /// Another app has the audio.
    case interrupted

    static func resolve(
        assistant: DuplexVoiceController.AssistantState, isMuted: Bool, isInterrupted: Bool
    ) -> Self {
        if isInterrupted { return .interrupted }
        if isMuted { return .muted }
        switch assistant {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        }
    }

    /// How far the voice moves the mascot, 0 to 1: yours while it listens, its own while it speaks.
    func level(mic: Float, playback: Float) -> Double {
        let raw: Float = switch self {
        case .listening: mic
        case .speaking: playback
        case .thinking, .muted, .interrupted: 0
        }
        return Double(min(1, max(0, raw * 6)))
    }

    var mood: CantripMascotMood {
        switch self {
        case .listening: .listening
        case .thinking: .thinking
        case .speaking: .speaking
        case .muted: .sleeping
        case .interrupted: .concerned
        }
    }

    var title: String {
        switch self {
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .speaking: "Speaking"
        case .muted: "Muted"
        case .interrupted: "Paused by another app"
        }
    }

    var systemImage: String {
        switch self {
        case .listening: "ear"
        case .thinking: "ellipsis"
        case .speaking: "waveform"
        case .muted: "mic.slash.fill"
        case .interrupted: "pause.fill"
        }
    }

    var canHear: Bool { self != .muted && self != .interrupted }

    /// The mark on the mascot, for states its pose alone doesn't tell apart when it's small or still.
    var badge: String? {
        self == .listening || self == .speaking ? nil : systemImage
    }

    fileprivate var badgeColor: Color {
        switch self {
        case .interrupted: Color(red: 0.68, green: 0.33, blue: 0)
        case .muted: Color(red: 0.33, green: 0.35, blue: 0.42)
        default: Color(red: 0.2, green: 0.26, blue: 0.75)
        }
    }
}

extension DuplexVoiceController {
    var presence: DuplexVoicePresence {
        .resolve(assistant: assistantState, isMuted: isMuted, isInterrupted: isAudioInterrupted)
    }
}

/// The mascot set in Cantrip, in a call: it listens, thinks and speaks, and moves with the voice.
/// Drawn from levels the call already publishes, so it never touches the audio. Reduce Motion,
/// Low Power Mode and an inactive scene hold it still; the state then shows in its pose and badge.
struct DuplexVoiceMascot: View {
    let presence: DuplexVoicePresence
    var level: Double = 0
    let size: CGFloat
    var tint: Color = .accentColor
    var name = CantripMascotName.defaultName
    /// Private Local sessions never show a custom pack from the Mac.
    var isLocalPrivate = false
    /// Renders one fixed frame for tests.
    var frameTime: TimeInterval? = nil
    @AppStorage(CantripMascotOutfit.storageKey) private var outfit: CantripMascotOutfit = .luma
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        let move = reduceMotion || lowPowerMode ? 0 : level
        ZStack {
            Circle()
                .fill(tint.opacity(presence.canHear ? 0.16 : 0.08))
                .scaleEffect(0.86 + move * 0.14)
            CantripMascotView(
                mood: presence.mood, outfit: outfit, size: size * 0.82, frameTime: frameTime,
                isLocalPrivate: isLocalPrivate, showsBackground: false, audioLevel: move, framesPerSecond: 20
            )
            // Every kind of mascot, custom pictures included, stretches with the voice.
            .scaleEffect(x: 1 - move * 0.03, y: 1 + move * 0.09, anchor: .bottom)
            .opacity(presence.canHear ? 1 : 0.6)
            if let badge = presence.badge {
                let side = max(16, size * 0.27)
                Image(systemName: badge)
                    .font(.system(size: side * 0.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: side, height: side)
                    .background(presence.badgeColor, in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: move)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(name)
        .accessibilityValue(presence.title)
        .accessibilityIdentifier("duplex.mascot")
    }
}

extension DuplexVoiceMascot {
    @MainActor
    init(_ duplex: DuplexVoiceController, size: CGFloat, tint: Color, name: String = CantripMascotName.defaultName,
         isLocalPrivate: Bool = false) {
        let presence = duplex.presence
        self.init(presence: presence, level: presence.level(mic: duplex.micLevel, playback: duplex.playbackLevel),
                  size: size, tint: tint, name: name, isLocalPrivate: isLocalPrivate)
    }
}
