import SwiftUI

/// A live call and what it shows. iPhone and the folded Duo: the display fills the screen above one
/// compact dock with a single caption line. Unfolded: the display on the left of the fold, and the
/// voice, captions, timers and controls on the right, under headers of the same height.
struct FamiliarLiveVoice: View {
    @ObservedObject var duplex: DuplexVoiceController
    @ObservedObject var displays: FamiliarVoiceDisplays
    @ObservedObject var timers: FamiliarTimers
    let remote: CantripRemoteModel
    let isTwoPane: Bool
    let onEnd: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.familiarMascotName) private var mascotName

    static let examples = ["What's the weather today?", "Give me a quick pasta recipe", "Start a 10 minute timer"]

    var body: some View {
        GeometryReader { geo in
            if isTwoPane {
                panes(geo)
            } else {
                compact(width: geo.size.width)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            timers.settle()
            if duplex.isAudioInterrupted { duplex.resumeFromInterruption() }
        }
        .onChange(of: duplex.mode, initial: true) { _, mode in
            // The Mac learns which timers already run on this device.
            if mode.isLiveDuplex { duplex.sendScreenMessage(timers.snapshot) }
        }
    }

    // MARK: iPhone and the folded Duo

    private func compact(width: CGFloat) -> some View {
        stage(width: width, showsTitle: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The page scrolls behind the dock and fades out under it, instead of being cut above it.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    shelf
                    FamiliarVoiceDock(duplex: duplex, showsMascot: displays.current != nil, onEnd: onEnd)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
                .padding(.top, 10)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
    }

    /// Timers beside another display, and the last few displays.
    @ViewBuilder
    private var shelf: some View {
        let chips = displays.current?.isTimers == true ? [] : timers.timers
        if !chips.isEmpty || !displays.recent.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(chips) { FamiliarTimerChip(timer: $0, timers: timers, show: displays.openTimers) }
                    ForEach(displays.recent) { FamiliarRecentDisplayChip(display: $0) { displays.open($0.id) } }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .accessibilityIdentifier("familiar.voice.shelf")
        }
    }

    // MARK: The unfolded Duo

    private func panes(_ geo: GeometryProxy) -> some View {
        let split = FamiliarTwoPane.columns(width: geo.size.width, fold: FamiliarDivisionReader.activeFold(in: geo))
        let p = FamiliarPalette.of(scheme)
        return HStack(spacing: split.gap) {
            VStack(spacing: 0) {
                FamiliarPaneHeader(title: displays.current?.title ?? "On screen",
                                   subtitle: displays.current.map(subtitle) ?? "What you ask for shows here") {
                    FamiliarGlyph(symbol: displays.current?.symbol ?? "rectangle.on.rectangle", tint: p.accent, size: 38)
                }
                stage(width: split.left - FamiliarTwoPane.inset * 2, showsTitle: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, FamiliarTwoPane.inset)
            .frame(width: split.left)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("familiar.voice.pane.display")

            VStack(spacing: 0) {
                FamiliarPaneHeader(title: mascotName, subtitle: FamiliarVoiceStatus.text(duplex)) {
                    FamiliarGlyph(symbol: duplex.presence.systemImage, tint: p.accent, size: 38)
                }
                FamiliarVoicePane(duplex: duplex, displays: displays, timers: timers, onEnd: onEnd)
            }
            .padding(.horizontal, FamiliarTwoPane.inset)
            .frame(width: split.right)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("familiar.voice.pane.voice")
        }
        .overlay {
            if split.gap == 0 {
                Rectangle().fill(p.rule).frame(width: 1).padding(.vertical, 12)
                    .position(x: split.left, y: geo.size.height / 2)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
    }

    private func subtitle(_ display: FamiliarVoiceDisplay) -> String {
        if !display.complete { return "Getting it…" }
        if let step = display.step, !display.steps.isEmpty {
            return ["Step \(step + 1) of \(display.steps.count)", display.subtitle].compactMap { $0 }.joined(separator: " · ")
        }
        if display.isTimers { return timers.summary }
        return display.subtitle ?? (display.kind == "weather" ? "Forecast" : display.kind.capitalized)
    }

    // MARK: What is shown

    @ViewBuilder
    private func stage(width: CGFloat, showsTitle: Bool) -> some View {
        if let display = displays.current, let spaceID = display.spaceID {
            CantripSpaceRunnerScreen(remote: remote, spaceID: spaceID, initialSummary: nil, openChat: { _ in },
                                     sendToChat: { duplex.say($0) }, embeddedInInspector: true)
                .clipShape(.rect(cornerRadius: 26))
                .padding(.horizontal, showsTitle ? 12 : 0)
                .padding(.vertical, 10)
                .id(display.id)
                .onAppear { displays.drawn() }
                .accessibilityIdentifier("familiar.voice.display.space")
        } else if let display = displays.current {
            FamiliarVoiceDisplayView(display: display, displays: displays, remote: remote, width: width, showsTitle: showsTitle,
                                     say: { duplex.say($0) })
                .id(display.id)
        } else {
            FamiliarVoiceIdle(duplex: duplex, showsMascot: showsTitle, examples: Self.examples)
        }
    }
}

enum FamiliarVoiceStatus {
    @MainActor
    static func text(_ duplex: DuplexVoiceController) -> String {
        if duplex.isAudioInterrupted { return "Paused by another app" }
        if duplex.isMuted { return "Muted" }
        if let delegation = duplex.activeDelegation, duplex.assistantState != .speaking {
            return delegation.detail.isEmpty ? "Working on it…" : delegation.detail
        }
        switch duplex.assistantState {
        case .speaking: return "Speaking"
        case .thinking: return "Thinking…"
        case .listening: return duplex.micLevel >= 0.008 ? "Hearing you…" : "Listening"
        }
    }

    /// In the caption's place before anything is said.
    static func prompt(_ presence: DuplexVoicePresence) -> String {
        switch presence {
        case .muted: "The microphone is off"
        case .interrupted: "Tap the microphone to go on"
        case .listening, .thinking, .speaking: "Say anything"
        }
    }

    /// The one caption line: your words while you talk or it thinks, its words while it speaks.
    @MainActor
    static func caption(_ duplex: DuplexVoiceController) -> (text: String, isYours: Bool)? {
        let yours = duplex.userTranscript, its = duplex.assistantTranscript
        if duplex.assistantState == .speaking || yours.isEmpty { return its.isEmpty ? nil : (its, false) }
        if duplex.assistantState == .thinking || its.isEmpty { return (yours, true) }
        return (its, false)
    }
}

/// Nothing on screen yet: the last answer large, or what can be asked.
private struct FamiliarVoiceIdle: View {
    @ObservedObject var duplex: DuplexVoiceController
    let showsMascot: Bool
    let examples: [String]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        let reply = duplex.assistantTranscript.isEmpty ? (duplex.lastDelegationSummary ?? "") : duplex.assistantTranscript
        ScrollView {
            VStack(spacing: 22) {
                if showsMascot { FamiliarVoiceMascot(duplex: duplex, size: reply.isEmpty ? 168 : 104) }
                if reply.isEmpty {
                    VStack(spacing: 10) {
                        Text("Try asking").familiarFont(15).foregroundStyle(p.secondary)
                        ForEach(examples, id: \.self) { example in
                            Button { duplex.say(example) } label: {
                                Text(example).familiarFont(17, .medium).foregroundStyle(p.ink)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 18).padding(.vertical, 12)
                                    .frame(minHeight: 48)
                                    .background(.regularMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Text(reply).familiarFont(24, .medium).foregroundStyle(p.ink)
                        .frame(maxWidth: 620, alignment: .leading)
                        .accessibilityIdentifier("familiar.voice.reply")
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }
}

/// The mascot set in Cantrip, in the call's own colours and under its own name.
struct FamiliarVoiceMascot: View {
    @ObservedObject var duplex: DuplexVoiceController
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.familiarMascotName) private var mascotName

    var body: some View {
        DuplexVoiceMascot(duplex, size: size, tint: FamiliarPalette.of(scheme).accent, name: mascotName)
    }
}

/// Mute, stop talking and end, as round buttons.
private struct FamiliarVoiceButton: View {
    let symbol: String
    let label: String
    let identifier: String
    let size: CGFloat
    let foreground: Color
    let background: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private extension View {
    @MainActor
    func muteButton(_ duplex: DuplexVoiceController, _ p: FamiliarPalette, size: CGFloat) -> FamiliarVoiceButton {
        let isOff = duplex.isMuted || duplex.isAudioInterrupted
        return FamiliarVoiceButton(symbol: isOff ? "mic.slash.fill" : "mic.fill",
                                   label: duplex.isAudioInterrupted ? "Resume listening" : (duplex.isMuted ? "Unmute microphone" : "Mute microphone"),
                                   identifier: "duplex.mute", size: size, foreground: isOff ? p.onAccent : p.ink,
                                   background: isOff ? p.accent : p.rule) { duplex.toggleMute() }
    }

    func endButton(_ size: CGFloat, _ onEnd: @escaping () -> Void) -> FamiliarVoiceButton {
        FamiliarVoiceButton(symbol: "phone.down.fill", label: "End voice session", identifier: "duplex.end", size: size,
                            foreground: .white, background: Color(familiarHex: 0xB3261E), action: onEnd)
    }
}

/// The compact voice state: mute, one caption line (a tap stops the speech), end.
private struct FamiliarVoiceDock: View {
    @ObservedObject var duplex: DuplexVoiceController
    /// Beside a display. With nothing on screen the mascot has the page to itself.
    let showsMascot: Bool
    let onEnd: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        let isSpeaking = duplex.assistantState == .speaking
        let caption = FamiliarVoiceStatus.caption(duplex)
        HStack(spacing: showsMascot ? 8 : 12) {
            muteButton(duplex, p, size: 50)
            if showsMascot { FamiliarVoiceMascot(duplex: duplex, size: 48) }
            Button { duplex.triggerBargeIn() } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(isSpeaking ? "Speaking · tap to stop" : FamiliarVoiceStatus.text(duplex))
                        .familiarFont(13).foregroundStyle(p.secondary)
                    Text(caption?.text ?? FamiliarVoiceStatus.prompt(duplex.presence)).familiarFont(16, .medium)
                        .foregroundStyle(caption == nil ? p.secondary : p.ink)
                        .truncationMode(caption?.isYours == false ? .tail : .head)
                        .accessibilityIdentifier("familiar.voice.caption")
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not `.disabled`, which would dim the caption.
            .allowsHitTesting(isSpeaking)
            .accessibilityHint(isSpeaking ? "Stops speaking" : "")
            .accessibilityIdentifier("duplex.bargeIn")
            endButton(50, onEnd)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(8)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.voice.dock")
    }
}

/// The unfolded Duo's right side.
private struct FamiliarVoicePane: View {
    @ObservedObject var duplex: DuplexVoiceController
    @ObservedObject var displays: FamiliarVoiceDisplays
    @ObservedObject var timers: FamiliarTimers
    let onEnd: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(spacing: 14) {
            ScrollView {
                VStack(spacing: 18) {
                    FamiliarVoiceMascot(duplex: duplex, size: 152)
                    VStack(alignment: .leading, spacing: 10) {
                        if !duplex.userTranscript.isEmpty {
                            Text(duplex.userTranscript).familiarFont(16).foregroundStyle(p.secondary).lineLimit(3)
                        }
                        // With nothing on the left, the answer is there in full.
                        if displays.current != nil, !duplex.assistantTranscript.isEmpty {
                            Text(duplex.assistantTranscript).familiarFont(20, .medium).foregroundStyle(p.ink)
                                .accessibilityIdentifier("familiar.voice.caption")
                        }
                    }
                    // Room for a usual answer, so the mascot keeps its place from one to the next.
                    .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
            .defaultScrollAnchor(.center, for: .alignment)
            shelf
            HStack(spacing: 22) {
                muteButton(duplex, p, size: 62)
                FamiliarVoiceButton(symbol: "hand.raised.fill", label: "Stop speaking", identifier: "duplex.bargeIn", size: 62,
                                    foreground: duplex.assistantState == .speaking ? p.onAccent : p.secondary,
                                    background: duplex.assistantState == .speaking ? p.accent : p.rule) { duplex.triggerBargeIn() }
                    .disabled(duplex.assistantState != .speaking)
                endButton(62, onEnd)
            }
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private var shelf: some View {
        let chips = displays.current?.isTimers == true ? [] : timers.timers
        if !chips.isEmpty || !displays.recent.isEmpty {
            let row = HStack(spacing: 8) {
                ForEach(chips) { FamiliarTimerChip(timer: $0, timers: timers, show: displays.openTimers) }
                ForEach(displays.recent) { FamiliarRecentDisplayChip(display: $0) { displays.open($0.id) } }
            }
            // Together in the middle; a row too long for the page scrolls.
            ViewThatFits(in: .horizontal) {
                row
                ScrollView(.horizontal) { row }.scrollIndicators(.hidden)
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("familiar.voice.shelf")
        }
    }
}

/// A display to go back to.
private struct FamiliarRecentDisplayChip: View {
    let display: FamiliarVoiceDisplay
    let open: (FamiliarVoiceDisplay) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        Button { open(display) } label: {
            Label(display.title, systemImage: display.symbol)
                .familiarFont(14, .medium).foregroundStyle(p.ink).lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.regularMaterial, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(display.title)")
        .accessibilityIdentifier("familiar.voice.recent")
    }
}

#if DEBUG
/// UI tests: `FAMILIAR_UITEST_VOICE_SAY="first|second"` asks those things in the call the way a display's
/// button does, against a paired test host. No microphone is used. `@speaking` (or listening, thinking,
/// muted, interrupted) holds the call in that state instead; `FAMILIAR_UITEST_VOICE_PACE` is the seconds
/// between lines.
struct FamiliarVoiceUITestScript {
    let lines: [String]
    private var pace: Double { ProcessInfo.processInfo.environment["FAMILIAR_UITEST_VOICE_PACE"].flatMap(Double.init) ?? 2 }

    static var current: FamiliarVoiceUITestScript? {
        guard let raw = ProcessInfo.processInfo.environment["FAMILIAR_UITEST_VOICE_SAY"], !raw.isEmpty else { return nil }
        return .init(lines: raw.split(separator: "|").map(String.init))
    }

    @MainActor
    func run(on duplex: DuplexVoiceController) async {
        for line in lines {
            try? await Task.sleep(for: .seconds(pace)) // check:allow-timer: DEBUG UI-test pacing between scripted asks
            if line.hasPrefix("@"), let presence = DuplexVoicePresence.allCases.first(where: { "@\($0)" == line }) {
                duplex.showForTests(presence, level: 0.12)
            } else if line.contains(where: \.isLetter) { duplex.say(line) }
        }
    }
}
#endif
