import SwiftUI

// Muse-style animated Pip mascot for Apple Watch (`CantripWatch`).
// Adapts Cantrip's hooded plush mascot ("Pip") natively in SwiftUI `Canvas` using pure vector
// shapes (zero animated `Text` rasterization per frame), reacting live to voice level, duplex
// state, pending approvals, celebrations, and errors.

enum WatchMascotMood: Equatable, CaseIterable {
    case idle
    case listening
    case thinking
    case speaking
    case waitingForApproval
    case celebrating
    case error

    static func resolve(
        phase: WatchVoiceModel.Phase,
        hasPendingApproval: Bool,
        isCelebrating: Bool
    ) -> Self {
        if hasPendingApproval { return .waitingForApproval }
        if isCelebrating { return .celebrating }
        switch phase {
        case .ready: return .idle
        case .listening: return .listening
        case .sending, .thinking: return .thinking
        case .speaking: return .speaking
        case .failed: return .error
        }
    }

    var ringColor: Color {
        switch self {
        case .idle: return .cantripAccent
        case .listening: return Color(red: 0.98, green: 0.34, blue: 0.44)
        case .thinking: return Color(red: 0.99, green: 0.78, blue: 0.32)
        case .speaking: return Color(red: 0.32, green: 0.84, blue: 0.82)
        case .waitingForApproval: return Color(red: 1.0, green: 0.68, blue: 0.22)
        case .celebrating: return Color(red: 0.32, green: 0.86, blue: 0.52)
        case .error: return .orange
        }
    }

    var badgeText: String {
        switch self {
        case .idle: return "Tap to talk"
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking"
        case .waitingForApproval: return "Needs approval"
        case .celebrating: return "Done!"
        case .error: return "Tap to retry"
        }
    }

    var dynamicState: CantripDynamicMascotState {
        switch self {
        case .idle: return .idle
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        case .waitingForApproval: return .curious
        case .celebrating: return .idle
        case .error: return .concerned
        }
    }
}

enum WatchMascotOutfit: String, CaseIterable, Identifiable {
    case luma
    case starryPlush
    case dinoHoodie
    case pandaKitty

    static let storageKey = "cantrip.mascot.outfit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .luma: return "Luma"
        case .starryPlush: return "Starry Plush"
        case .dinoHoodie: return "Dino Hoodie"
        case .pandaKitty: return "Panda Kitty"
        }
    }

    var isCat: Bool { self == .pandaKitty }
    var isLuma: Bool { self == .luma }

    struct Palette {
        let background: [Color]
        let hood: [Color]
        let recess: Color
        let paw: [Color]
        let accent: Color
    }

    var palette: Palette {
        switch self {
        case .luma:
            return Palette(
                background: [Color(red: 0.10, green: 0.16, blue: 0.26), .black],
                hood: [Color(red: 0.96, green: 0.95, blue: 1.0), Color(red: 0.80, green: 0.73, blue: 1.0),
                       Color(red: 0.49, green: 0.39, blue: 0.90)],
                recess: Color(red: 0.10, green: 0.07, blue: 0.20),
                paw: [Color(red: 0.80, green: 0.73, blue: 1.0), Color(red: 0.49, green: 0.39, blue: 0.90)],
                accent: Color(red: 0.36, green: 0.91, blue: 0.86)
            )
        case .starryPlush:
            return Palette(
                background: [Color(red: 0.24, green: 0.17, blue: 0.44), Color(red: 0.05, green: 0.035, blue: 0.11)],
                hood: [Color(red: 0.86, green: 0.79, blue: 1.0), Color(red: 0.67, green: 0.55, blue: 0.95),
                       Color(red: 0.48, green: 0.35, blue: 0.83)],
                recess: Color(red: 0.34, green: 0.22, blue: 0.64),
                paw: [Color(red: 0.84, green: 0.76, blue: 1.0), Color(red: 0.70, green: 0.59, blue: 0.97)],
                accent: Color(red: 0.64, green: 0.50, blue: 1.0)
            )
        case .dinoHoodie:
            return Palette(
                background: [Color(red: 0.13, green: 0.30, blue: 0.20), Color(red: 0.03, green: 0.08, blue: 0.06)],
                hood: [Color(red: 0.64, green: 0.90, blue: 0.52), Color(red: 0.39, green: 0.75, blue: 0.37),
                       Color(red: 0.22, green: 0.55, blue: 0.27)],
                recess: Color(red: 0.12, green: 0.38, blue: 0.18),
                paw: [Color(red: 0.60, green: 0.87, blue: 0.50), Color(red: 0.40, green: 0.72, blue: 0.38)],
                accent: Color(red: 0.36, green: 0.82, blue: 0.46)
            )
        case .pandaKitty:
            return Palette(
                background: [Color(red: 0.18, green: 0.28, blue: 0.23), Color(red: 0.04, green: 0.07, blue: 0.07)],
                hood: [.white, Color(red: 0.95, green: 0.95, blue: 0.97), Color(red: 0.80, green: 0.81, blue: 0.85)],
                recess: Color(red: 0.20, green: 0.21, blue: 0.26),
                paw: [Color(red: 0.30, green: 0.30, blue: 0.34), Color(red: 0.12, green: 0.12, blue: 0.16)],
                accent: Color(red: 0.92, green: 0.54, blue: 0.20)
            )
        }
    }
}

/// Geometry helper positioning Pip edge-to-edge across the entire Watch screen while keeping
/// the top-right system clock readable and the bottom corners clear for Settings / Mute / End.
struct WatchFullScreenMascotLayout: Equatable {
    let canvasSize: CGSize
    let scale: CGFloat
    let origin: CGPoint

    init(canvasSize: CGSize) {
        self.canvasSize = canvasSize
        let s = min(canvasSize.width * 1.15, canvasSize.height * 0.94)
        self.scale = s
        self.origin = CGPoint(
            x: (canvasSize.width - s) * 0.5,
            y: canvasSize.height * 0.035
        )
    }

    var hoodBounds: CGRect {
        CGRect(
            x: origin.x + 0.112 * scale,
            y: origin.y + 0.19 * scale,
            width: 0.776 * scale,
            height: 1.00 * scale
        )
    }

    var faceBounds: CGRect {
        CGRect(
            x: origin.x + 0.29 * scale,
            y: origin.y + 0.388 * scale,
            width: 0.42 * scale,
            height: 0.364 * scale
        )
    }
}

/// Full-screen edge-to-edge animated companion for Apple Watch (idle + active full-duplex).
/// Renders Concept C ("Luma"), any dynamically hot-loaded Mac host vector/sprite pack, or
/// built-in hooded plush outfits in a full-bleed SwiftUI `Canvas` with zero `Text` rasterization.
struct WatchFullScreenMascotView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.luma.rawValue

    let mood: WatchMascotMood
    let level: Float
    var isMuted: Bool = false
    var isDuplexLive: Bool = false
    var hostMascot: CantripHostMascotSummary? = nil
    var hostSprite: CantripDecodedSpriteMascot? = nil
    var frameTime: TimeInterval? = nil

    private var outfit: WatchMascotOutfit {
        WatchMascotOutfit(rawValue: outfitRaw) ?? .luma
    }

    private var animates: Bool {
        frameTime == nil && !reduceMotion && scenePhase == .active
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !animates)) { timeline in
            let time = frameTime ?? (animates ? timeline.date.timeIntervalSinceReferenceDate : 1.0)
            let clampedLevel = Double(min(max(level, 0), 1))
            let hasMotion = animates || frameTime != nil
            Canvas { context, canvasSize in
                if let hostSprite, hostMascot?.isSprite == true {
                    CantripSpriteMascotRenderer(
                        sprite: hostSprite,
                        state: isMuted ? .idle : mood.dynamicState,
                        layout: .fullscreen,
                        time: time,
                        audioLevel: isMuted ? 0 : clampedLevel,
                        motion: hasMotion,
                        isAlwaysOn: false,
                        dark: true
                    ).draw(in: &context, size: canvasSize)
                } else if let pack = hostMascot, pack.isSprite {
                    CantripSpriteMascotPlaceholderRenderer(
                        palette: pack.palette,
                        layout: .fullscreen,
                        time: time,
                        motion: hasMotion,
                        dark: true
                    ).draw(in: &context, size: canvasSize)
                } else if let pack = hostMascot, pack.isDynamicVector {
                    CantripDynamicMascotRenderer(
                        spec: pack.vectorSpec ?? .luma,
                        palette: pack.palette ?? .luma,
                        state: isMuted ? .idle : mood.dynamicState,
                        layout: .fullscreen,
                        time: time,
                        audioLevel: isMuted ? 0 : clampedLevel,
                        motion: hasMotion,
                        isAlwaysOn: false,
                        celebration: mood == .celebrating ? 0.35 : nil
                    ).draw(in: &context, size: canvasSize)
                } else if outfit.isLuma {
                    CantripDynamicMascotRenderer(
                        spec: .luma,
                        palette: .luma,
                        state: isMuted ? .idle : mood.dynamicState,
                        layout: .fullscreen,
                        time: time,
                        audioLevel: isMuted ? 0 : clampedLevel,
                        motion: hasMotion,
                        isAlwaysOn: false,
                        celebration: mood == .celebrating ? 0.35 : nil
                    ).draw(in: &context, size: canvasSize)
                } else {
                    WatchMascotRenderer(
                        mood: mood,
                        outfit: outfit,
                        time: time,
                        level: clampedLevel,
                        motion: hasMotion,
                        isMuted: isMuted,
                        isDuplexLive: isDuplexLive
                    ).drawFullScreen(in: &context, size: canvasSize)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Compact circular mascot avatar used inside urgent interactive card headers.
struct WatchMascotView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.luma.rawValue

    let mood: WatchMascotMood
    let level: Float
    var size: CGFloat = 92
    var compactHalo: Bool = false
    var hostMascot: CantripHostMascotSummary? = nil
    var hostSprite: CantripDecodedSpriteMascot? = nil
    var frameTime: TimeInterval? = nil

    private var outfit: WatchMascotOutfit {
        WatchMascotOutfit(rawValue: outfitRaw) ?? .luma
    }

    private var animates: Bool {
        frameTime == nil && !reduceMotion && scenePhase == .active
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !animates)) { timeline in
            let time = frameTime ?? (animates ? timeline.date.timeIntervalSinceReferenceDate : 1.0)
            let clampedLevel = CGFloat(min(max(level, 0), 1))
            let hasMotion = animates || frameTime != nil
            let haloPad: CGFloat = compactHalo ? 8 : 16
            ZStack {
                // Audio-reactive / mood halo rings drawn with pure shapes (zero Text rasterization).
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [mood.ringColor.opacity(0.36), mood.ringColor.opacity(0.0)],
                            center: .center,
                            startRadius: size * 0.34,
                            endRadius: size * (compactHalo ? 0.56 : (0.64 + clampedLevel * 0.14))
                        )
                    )
                    .frame(width: size + haloPad, height: size + haloPad)

                if mood == .listening || mood == .speaking || mood == .waitingForApproval {
                    let pulse = animates ? (0.5 + 0.5 * sin(time * (mood == .listening ? 5.5 : 3.6))) : 0.65
                    let ringExtra = compactHalo ? (4 + CGFloat(pulse) * 2.5) : (8 + clampedLevel * 12 + CGFloat(pulse) * 4)
                    Circle()
                        .stroke(mood.ringColor.opacity(0.45 + 0.35 * pulse), lineWidth: compactHalo ? 2.0 : 2.5)
                        .frame(width: size + ringExtra, height: size + ringExtra)
                }

                Canvas { context, canvasSize in
                    if let hostSprite, hostMascot?.isSprite == true {
                        CantripSpriteMascotRenderer(
                            sprite: hostSprite,
                            state: mood.dynamicState,
                            layout: .avatar,
                            time: time,
                            audioLevel: Double(clampedLevel),
                            motion: hasMotion,
                            isAlwaysOn: false,
                            dark: true
                        ).draw(in: &context, size: canvasSize)
                    } else if let pack = hostMascot, pack.isSprite {
                        CantripSpriteMascotPlaceholderRenderer(
                            palette: pack.palette,
                            layout: .avatar,
                            time: time,
                            motion: hasMotion,
                            dark: true
                        ).draw(in: &context, size: canvasSize)
                    } else if let pack = hostMascot, pack.isDynamicVector {
                        CantripDynamicMascotRenderer(
                            spec: pack.vectorSpec ?? .luma,
                            palette: pack.palette ?? .luma,
                            state: mood.dynamicState,
                            layout: .avatar,
                            time: time,
                            audioLevel: Double(clampedLevel),
                            motion: hasMotion
                        ).draw(in: &context, size: canvasSize)
                    } else if outfit.isLuma {
                        CantripDynamicMascotRenderer(
                            spec: .luma,
                            palette: .luma,
                            state: mood.dynamicState,
                            layout: .avatar,
                            time: time,
                            audioLevel: Double(clampedLevel),
                            motion: hasMotion
                        ).draw(in: &context, size: canvasSize)
                    } else {
                        WatchMascotRenderer(
                            mood: mood,
                            outfit: outfit,
                            time: time,
                            level: Double(clampedLevel),
                            motion: hasMotion
                        ).draw(in: &context, size: canvasSize)
                    }
                }
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay {
                    Circle().strokeBorder(mood.ringColor.opacity(0.75), lineWidth: compactHalo ? 1.5 : 2)
                }
                .shadow(color: mood.ringColor.opacity(0.35), radius: compactHalo ? 3 : 6, y: compactHalo ? 1 : 2)
            }
            .frame(width: size + haloPad, height: size + haloPad)
        }
        .accessibilityHidden(true)
    }
}

struct WatchMascotRenderer {
    let mood: WatchMascotMood
    let outfit: WatchMascotOutfit
    let time: TimeInterval
    let level: Double
    let motion: Bool
    var isMuted: Bool = false
    var isDuplexLive: Bool = false
    /// Pure `#000000` OLED backdrop mode for Pendant Always-On Display (zero stars/gradient fill).
    var isAlwaysOnOLED: Bool = false

    private static let ink = Color(red: 0.15, green: 0.11, blue: 0.22)

    private static let ambientStars: [(x: Double, y: Double, r: Double, phase: Double)] = [
        (0.14, 0.20, 1.3, 0.0),
        (0.26, 0.13, 1.0, 1.7),
        (0.86, 0.25, 1.3, 3.1),
        (0.11, 0.44, 1.1, 4.4),
        (0.89, 0.48, 1.2, 2.2),
        (0.50, 0.12, 1.0, 5.1),
    ]

    /// Full-bleed Watch canvas: fills the entire rectangular/rounded screen edge-to-edge with a
    /// mood-reactive cosmic backdrop (or pure `#000000` OLED in Always-On pendant mode) and
    /// full-scale Pip (no small circular crop or border).
    func drawFullScreen(in context: inout GraphicsContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let palette = outfit.palette
        let t = motion ? time : 1.0
        let energy = min(max(level, 0), 1)
        let auraColor: Color = isMuted ? Color(red: 0.92, green: 0.56, blue: 0.18) : mood.ringColor

        if isAlwaysOnOLED {
            // Pure #000000 OLED off-pixel background for burn-in safety & pendant battery life.
            context.fill(Path(rect), with: .color(.black))
            let isVoiceActive = !isMuted && (isDuplexLive || mood == .listening || mood == .speaking || mood == .thinking || mood == .waitingForApproval)
            if isVoiceActive {
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.54)
                let radius = min(size.width, size.height) * 0.44
                context.stroke(
                    Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                    with: .color(auraColor.opacity(0.28)),
                    lineWidth: 2.0
                )
            }
            let layout = WatchFullScreenMascotLayout(canvasSize: size)
            var mascotContext = context
            mascotContext.translateBy(x: layout.origin.x, y: layout.origin.y)
            drawFigure(in: &mascotContext, s: layout.scale, fullScreen: true)
            return
        }

        // 1. Deep edge-to-edge backdrop (dark near top edge so watchOS system clock stays razor-sharp).
        context.fill(
            Path(rect),
            with: .radialGradient(
                Gradient(colors: [
                    palette.background[0],
                    palette.background[1],
                    Color(red: 0.02, green: 0.018, blue: 0.045),
                ]),
                center: CGPoint(x: size.width * 0.5, y: size.height * 0.56),
                startRadius: size.width * 0.06,
                endRadius: max(size.width, size.height) * 0.82
            )
        )

        // Subtle dark top vignette for top-right watchOS clock & top-left status contrast.
        context.fill(
            Path(CGRect(x: 0, y: 0, width: size.width, height: size.height * 0.26)),
            with: .linearGradient(
                Gradient(colors: [Color.black.opacity(0.55), Color.clear]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: size.height * 0.26)
            )
        )

        // 2. Mood- and audio-reactive bloom behind Pip.
        let breatheGlow = motion ? (0.5 + 0.5 * sin(t * 2.0)) : 0.5
        let isVoiceActive = !isMuted && (isDuplexLive || mood == .listening || mood == .speaking || mood == .thinking)
        let bloomOpacity: Double = isMuted
            ? 0.22
            : (isVoiceActive ? (0.34 + 0.28 * energy + 0.08 * breatheGlow) : (0.24 + 0.08 * breatheGlow))
        let bloomRadius = max(size.width, size.height) * (isVoiceActive ? (0.58 + 0.18 * energy) : 0.54)
        context.fill(
            Path(rect),
            with: .radialGradient(
                Gradient(colors: [
                    auraColor.opacity(bloomOpacity),
                    auraColor.opacity(bloomOpacity * 0.35),
                    Color.clear,
                ]),
                center: CGPoint(x: size.width * 0.5, y: size.height * 0.54),
                startRadius: size.width * 0.08,
                endRadius: bloomRadius
            )
        )

        // 3. Soft concentric audio-reactive ripples behind Pip during active voice.
        if !isMuted && (mood == .listening || mood == .speaking || mood == .waitingForApproval) {
            let speed = mood == .listening ? 2.4 : 1.9
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.56)
            let baseRadius = min(size.width, size.height) * 0.36
            for ring in 0..<2 {
                let phase = motion ? (t * speed * 0.38 + Double(ring) * 0.5).truncatingRemainder(dividingBy: 1.0) : (0.35 + Double(ring) * 0.35)
                let radius = baseRadius + CGFloat(phase) * size.width * (0.24 + 0.16 * energy)
                let alpha = (1.0 - phase) * (0.28 + 0.34 * energy)
                let ringRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(
                    Path(ellipseIn: ringRect),
                    with: .color(auraColor.opacity(alpha)),
                    lineWidth: 2.0 + CGFloat(energy) * 1.4
                )
            }
        }

        // 4. Subtle twinkling ambient stars in upper corners (avoiding top-right system clock).
        for star in Self.ambientStars {
            let twinkle = motion ? (0.45 + 0.55 * sin(t * 1.8 + star.phase)) : 0.7
            let r = star.r * (0.85 + 0.25 * twinkle)
            let pt = CGPoint(x: star.x * size.width, y: star.y * size.height)
            context.fill(
                Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                with: .color(.white.opacity(0.32 * twinkle))
            )
        }

        // 5. Draw Pip full-scale centered across the Watch display.
        let layout = WatchFullScreenMascotLayout(canvasSize: size)
        var mascotContext = context
        mascotContext.translateBy(x: layout.origin.x, y: layout.origin.y)
        drawFigure(in: &mascotContext, s: layout.scale, fullScreen: true)
    }

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let s = min(size.width, size.height)
        let palette = outfit.palette
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s, y: y * s) }

        // Background disc (compact circular avatar mode)
        context.fill(
            Path(ellipseIn: CGRect(x: 0, y: 0, width: s, height: s)),
            with: .radialGradient(
                Gradient(colors: palette.background),
                center: p(0.36, 0.28),
                startRadius: 0,
                endRadius: 0.78 * s
            )
        )

        drawFigure(in: &context, s: s, fullScreen: false)
    }

    private func drawFigure(in context: inout GraphicsContext, s: CGFloat, fullScreen: Bool) {
        let palette = outfit.palette
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s, y: y * s) }
        func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) -> Path {
            Path(ellipseIn: CGRect(x: (x - rx) * s, y: (y - ry) * s, width: rx * 2 * s, height: ry * 2 * s))
        }

        let t = motion ? time : 1.0
        let breathe = motion ? sin(t * 2 * .pi / 3.0) : 0
        let voiceBounce = (!isMuted && motion && (mood == .speaking || mood == .listening))
            ? min(max(level, 0), 1) * (fullScreen ? 0.028 : 0.015)
            : 0
        let hop: Double = mood == .celebrating && motion ? abs(sin(t * 7)) * 0.065 : 0
        let tilt: Double = switch mood {
        case .idle: 1.5 * sin(t * 2 * .pi / 6.5)
        case .listening: isMuted ? 1.2 * sin(t * 1.6) : (5.5 + 2.0 * sin(t * 2.8))
        case .thinking: 4.5 * sin(t * 2.4)
        case .speaking: 2.2 * sin(t * 3.8)
        case .waitingForApproval: -8.0 + 2.0 * sin(t * 2.2)
        case .celebrating: 4.0 * sin(t * 6.0)
        case .error: -5.0 + sin(t * 1.6)
        }

        var figure = context
        figure.translateBy(x: 0.5 * s, y: 0.96 * s)
        figure.rotate(by: .degrees(motion ? tilt : 0))
        figure.scaleBy(
            x: 1 - breathe * 0.01 + voiceBounce * 0.55,
            y: 1 + breathe * 0.02 + voiceBounce
        )
        figure.translateBy(x: -0.5 * s, y: -0.96 * s - hop * s)

        // Panda ears or Dino spikes behind the hood
        if outfit.isCat {
            for side in [-1.0, 1.0] {
                figure.fill(
                    oval(0.5 + side * 0.25, 0.27, 0.095, 0.095),
                    with: .color(Color(red: 0.16, green: 0.16, blue: 0.20))
                )
            }
        } else if outfit == .dinoHoodie {
            for (idx, angle) in [-0.55, -0.25, 0.0, 0.25, 0.55].enumerated() {
                let cx = 0.5 + sin(angle) * 0.36
                let cy = 0.23 + abs(angle) * 0.10
                var spike = Path()
                spike.move(to: p(cx - 0.04, cy + 0.06))
                spike.addLine(to: p(cx, cy - (idx == 2 ? 0.07 : 0.05)))
                spike.addLine(to: p(cx + 0.04, cy + 0.06))
                spike.closeSubpath()
                figure.fill(spike, with: .color(Color(red: 0.98, green: 0.78, blue: 0.34)))
            }
        }

        // Hood silhouette
        let hood = hoodPath(s)
        figure.fill(
            hood,
            with: .radialGradient(
                Gradient(colors: palette.hood),
                center: p(0.36, 0.30),
                startRadius: 0,
                endRadius: 0.78 * s
            )
        )
        figure.stroke(
            hood,
            with: .color(.white.opacity(fullScreen ? 0.20 : 0.32)),
            lineWidth: (fullScreen ? 0.0075 : 0.016) * s
        )

        // Face recess shadow
        figure.fill(oval(0.5, 0.585, 0.245, 0.215), with: .color(palette.recess.opacity(0.65)))

        // Face
        let faceColors: [Color] = outfit.isCat
            ? [Color(red: 0.85, green: 0.88, blue: 0.93), Color(red: 0.66, green: 0.70, blue: 0.78)]
            : [Color(red: 1.0, green: 0.97, blue: 0.94), Color(red: 0.98, green: 0.89, blue: 0.82)]
        figure.fill(
            oval(0.5, 0.57, 0.21, 0.182),
            with: .radialGradient(
                Gradient(colors: faceColors),
                center: p(0.45, 0.49),
                startRadius: 0,
                endRadius: 0.24 * s
            )
        )

        // Soft plush Dino teeth trim at upper hood rim
        if outfit == .dinoHoodie {
            for tx in [0.405, 0.468, 0.532, 0.595] {
                var tooth = Path()
                tooth.move(to: p(tx - 0.025, 0.392))
                tooth.addLine(to: p(tx, 0.432))
                tooth.addLine(to: p(tx + 0.025, 0.392))
                tooth.closeSubpath()
                figure.fill(tooth, with: .color(.white.opacity(0.92)))
            }
        }

        // Rosy cheeks
        for x in [0.365, 0.635] {
            figure.fill(
                oval(x, 0.618, 0.042, 0.025),
                with: .color(Color(red: 1.0, green: 0.50, blue: 0.62).opacity(0.55))
            )
        }

        // Eyes
        drawEyes(&figure, s: s, t: t, fullScreen: fullScreen)

        // Brows (error / waiting)
        if mood == .error {
            let style = StrokeStyle(lineWidth: 0.014 * s, lineCap: .round)
            for (outerX, innerX) in [(0.385, 0.448), (0.615, 0.552)] {
                var brow = Path()
                brow.move(to: p(outerX, 0.505))
                brow.addLine(to: p(innerX, 0.482))
                figure.stroke(brow, with: .color(Self.ink.opacity(0.85)), style: style)
            }
        }

        // Mouth
        drawMouth(&figure, s: s, t: t, fullScreen: fullScreen)

        // Little paws
        for x in [0.37, 0.63] {
            figure.fill(
                oval(x, 0.905, 0.068, 0.052),
                with: .linearGradient(
                    Gradient(colors: palette.paw),
                    startPoint: p(x, 0.85),
                    endPoint: p(x, 0.96)
                )
            )
        }

        // Gold star pin on Starry Plush hood
        if outfit == .starryPlush {
            var star = figure
            let spin = mood == .thinking ? t * 75 : (mood == .celebrating ? t * 180 : 0)
            star.translateBy(x: 0.62 * s, y: 0.21 * s)
            star.rotate(by: .degrees(14 + (motion ? spin : 0)))
            let starPath = Self.starPath(points: 5, outer: 0.078 * s, inner: 0.036 * s)
            star.fill(
                starPath,
                with: .linearGradient(
                    Gradient(colors: [Color(red: 1.0, green: 0.94, blue: 0.60), Color(red: 0.96, green: 0.68, blue: 0.22)]),
                    startPoint: CGPoint(x: 0, y: -0.078 * s),
                    endPoint: CGPoint(x: 0, y: 0.078 * s)
                )
            )
        }

        // Mood accent glyphs drawn strictly as vector shapes (zero Text inside Canvas)
        drawMoodAccents(&context, s: s, t: t, fullScreen: fullScreen)
    }

    private func hoodPath(_ s: CGFloat) -> Path {
        var path = Path()
        let steps = 96
        let exponent = 2.0 / 2.35
        for step in 0...steps {
            let theta = Double(step) / Double(steps) * 2 * .pi
            let fluff = 1 + 0.013 * sin(theta * 20)
            let c = cos(theta)
            let n = sin(theta)
            let pt = CGPoint(
                x: (0.5 + 0.388 * (c < 0 ? -1 : 1) * pow(abs(c), exponent) * fluff) * s,
                y: (0.69 + 0.50 * (n < 0 ? -1 : 1) * pow(abs(n), exponent) * fluff) * s
            )
            if step == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }

    private func drawEyes(_ context: inout GraphicsContext, s: CGFloat, t: Double, fullScreen: Bool) {
        let line = StrokeStyle(lineWidth: 0.020 * s, lineCap: .round)
        for x in [0.415, 0.585] {
            let y = 0.555
            if mood == .celebrating {
                var arc = Path()
                arc.move(to: CGPoint(x: (x - 0.032) * s, y: (y + 0.01) * s))
                arc.addQuadCurve(
                    to: CGPoint(x: (x + 0.032) * s, y: (y + 0.01) * s),
                    control: CGPoint(x: x * s, y: (y - 0.036) * s)
                )
                context.stroke(arc, with: .color(Self.ink), style: line)
                continue
            }
            let blinkPhase = t.truncatingRemainder(dividingBy: 4.5)
            let closed = motion && blinkPhase > 4.35 && (mood == .idle || isMuted)
            if closed {
                var dash = Path()
                dash.move(to: CGPoint(x: (x - 0.028) * s, y: y * s))
                dash.addLine(to: CGPoint(x: (x + 0.028) * s, y: y * s))
                context.stroke(dash, with: .color(Self.ink), style: line)
                continue
            }
            let (gx, gy, scale): (Double, Double, Double) = switch mood {
            case .thinking: (0.7, -0.8 + 0.15 * sin(t * 3), 1.0)
            case .listening: isMuted ? (0.0, 0.05, 0.98) : (-0.15, 0.0, 1.15)
            case .waitingForApproval: (0.35, -0.3, 1.18)
            case .error: (0.0, -0.15, 0.94)
            case .speaking: (0.0, 0.08, 1.06)
            default: (sin(t * 0.6) * 0.5, 0.0, 1.0)
            }
            let cx = x + gx * 0.012
            let cy = y + gy * 0.010
            let rx = 0.029 * scale
            let ry = 0.039 * scale
            context.fill(
                Path(ellipseIn: CGRect(x: (cx - rx) * s, y: (cy - ry) * s, width: rx * 2 * s, height: ry * 2 * s)),
                with: .color(Self.ink)
            )
            // Primary eye sparkle highlight
            context.fill(
                Path(ellipseIn: CGRect(x: (cx - 0.004) * s, y: (cy - ry * 0.72) * s, width: 0.021 * s, height: 0.021 * s)),
                with: .color(.white.opacity(0.95))
            )
            // Secondary subtle catchlight at full-screen scale
            if fullScreen {
                context.fill(
                    Path(ellipseIn: CGRect(x: (cx - rx * 0.55) * s, y: (cy + ry * 0.25) * s, width: 0.010 * s, height: 0.010 * s)),
                    with: .color(.white.opacity(0.65))
                )
            }
        }
    }

    private func drawMouth(_ context: inout GraphicsContext, s: CGFloat, t: Double, fullScreen: Bool) {
        let line = StrokeStyle(lineWidth: 0.016 * s, lineCap: .round)
        switch mood {
        case .speaking:
            let bounce = motion ? (0.35 + 0.65 * max(level, abs(sin(t * 9.5)) * 0.7)) : 0.6
            let ry = 0.009 + 0.022 * bounce
            let mouthRect = CGRect(x: 0.476 * s, y: (0.622 - ry) * s, width: 0.048 * s, height: ry * 2 * s)
            context.fill(
                Path(ellipseIn: mouthRect),
                with: .color(Color(red: 0.48, green: 0.20, blue: 0.32))
            )
            if fullScreen && ry > 0.016 {
                let tongueRect = CGRect(
                    x: 0.486 * s,
                    y: (0.622 + ry * 0.08) * s,
                    width: 0.028 * s,
                    height: ry * 0.85 * s
                )
                context.fill(
                    Path(ellipseIn: tongueRect),
                    with: .color(Color(red: 0.95, green: 0.48, blue: 0.58).opacity(0.85))
                )
            }
        case .waitingForApproval:
            context.stroke(
                Path(ellipseIn: CGRect(x: 0.486 * s, y: 0.604 * s, width: 0.028 * s, height: 0.032 * s)),
                with: .color(Self.ink),
                style: line
            )
        case .thinking:
            var m = Path()
            m.move(to: CGPoint(x: 0.484 * s, y: 0.624 * s))
            m.addQuadCurve(to: CGPoint(x: 0.532 * s, y: 0.616 * s), control: CGPoint(x: 0.510 * s, y: 0.632 * s))
            context.stroke(m, with: .color(Self.ink), style: line)
        case .error:
            var m = Path()
            m.move(to: CGPoint(x: 0.470 * s, y: 0.630 * s))
            m.addQuadCurve(to: CGPoint(x: 0.530 * s, y: 0.630 * s), control: CGPoint(x: 0.500 * s, y: 0.606 * s))
            context.stroke(m, with: .color(Self.ink), style: line)
        default:
            let wide = mood == .celebrating ? 0.038 : 0.028
            var m = Path()
            m.move(to: CGPoint(x: (0.5 - wide) * s, y: 0.610 * s))
            m.addQuadCurve(
                to: CGPoint(x: (0.5 + wide) * s, y: 0.610 * s),
                control: CGPoint(x: 0.5 * s, y: (mood == .celebrating ? 0.655 : 0.638) * s)
            )
            context.stroke(m, with: .color(Self.ink), style: line)
        }
    }

    private func drawMoodAccents(_ context: inout GraphicsContext, s: CGFloat, t: Double, fullScreen: Bool) {
        switch mood {
        case .thinking, .celebrating:
            let spots = fullScreen
                ? [(0.82, 0.24, 0.0), (0.87, 0.42, 2.0), (0.16, 0.26, 4.0)]
                : [(0.80, 0.18, 0.0), (0.88, 0.35, 2.0), (0.18, 0.22, 4.0)]
            for (x, y, phase) in spots {
                let pulse = motion ? max(0.15, 0.5 + 0.5 * sin(t * 3.8 + phase)) : 0.85
                var sp = context
                sp.translateBy(x: x * s, y: y * s)
                sp.scaleBy(x: pulse, y: pulse)
                sp.fill(
                    Self.starPath(points: 4, outer: 0.044 * s, inner: 0.014 * s),
                    with: .color(Color(red: 1.0, green: 0.84, blue: 0.36))
                )
            }
        case .listening where !isMuted && !fullScreen:
            for ring in 1...2 {
                let pulse = motion ? 0.4 + 0.6 * (0.5 + 0.5 * sin(t * 5.0 - Double(ring))) : 0.75
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: 0.80 * s, y: 0.50 * s),
                    radius: (0.045 + 0.045 * Double(ring)) * s,
                    startAngle: .degrees(-42),
                    endAngle: .degrees(42),
                    clockwise: false
                )
                context.stroke(
                    arc,
                    with: .color(mood.ringColor.opacity(pulse)),
                    style: StrokeStyle(lineWidth: 0.022 * s, lineCap: .round)
                )
            }
        case .waitingForApproval:
            // Amber attention badge with geometric exclamation mark (no Text inside Canvas)
            let bounce = motion ? 0.018 * sin(t * 4.5) : 0
            let bx = 0.81 * s, by = (0.22 + bounce) * s, br = 0.095 * s
            context.fill(
                Path(ellipseIn: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)),
                with: .color(Color(red: 1.0, green: 0.68, blue: 0.16))
            )
            var bar = Path()
            bar.move(to: CGPoint(x: bx, y: by - br * 0.52))
            bar.addLine(to: CGPoint(x: bx, y: by + br * 0.10))
            context.stroke(bar, with: .color(.black), style: StrokeStyle(lineWidth: 0.024 * s, lineCap: .round))
            let dotR = 0.015 * s
            context.fill(
                Path(ellipseIn: CGRect(x: bx - dotR, y: by + br * 0.34 - dotR, width: dotR * 2, height: dotR * 2)),
                with: .color(.black)
            )
        default:
            break
        }
    }

    private static func starPath(points: Int, outer: CGFloat, inner: CGFloat) -> Path {
        var path = Path()
        for idx in 0..<(points * 2) {
            let radius = idx.isMultiple(of: 2) ? outer : inner
            let angle = (Double(idx) / Double(points * 2)) * 2 * .pi - .pi / 2
            let pt = CGPoint(x: cos(angle) * radius, y: sin(angle) * radius)
            if idx == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

/// Minimal OLED Always-On Display wireframe Pip (`isLuminanceReduced`).
/// Uses strictly thin muted lavender strokes on pure black with zero fills and zero animation
/// to keep lit pixel area minimal and preserve Apple Watch Ultra battery life.
/// Full-screen, OLED-friendly dimmed mascot renderer for Pendant Always-On Display
/// (`isLuminanceReduced == true`). Uses zero high-frequency animation timers (`motion: false`),
/// enforces a pure `#000000` background, and keeps Luma, any dynamic host mascot pack, or built-in
/// plush outfit large, recognizable, and state-aware (calm idle vs. awake live voice).
struct WatchPendantAlwaysOnMascotView: View {
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.luma.rawValue

    let mood: WatchMascotMood
    let isMuted: Bool
    let isDuplexLive: Bool
    let opacity: Double
    let saturation: Double
    var hostMascot: CantripHostMascotSummary? = nil
    var hostSprite: CantripDecodedSpriteMascot? = nil

    private var outfit: WatchMascotOutfit {
        WatchMascotOutfit(rawValue: outfitRaw) ?? .luma
    }

    static func oledBlackPalette(from base: CantripHostMascotPalette) -> CantripHostMascotPalette {
        CantripHostMascotPalette(
            bgTop: "#000000",
            bgBottom: "#000000",
            primary: base.primary,
            secondary: base.secondary,
            accent: base.accent,
            eye: base.eye,
            cheek: base.cheek,
            ink: base.ink
        )
    }

    private var effectiveState: CantripDynamicMascotState {
        if isMuted { return .idle }
        return mood.dynamicState
    }

    private var staticVoiceLevel: Double {
        guard !isMuted else { return 0 }
        switch mood {
        case .speaking: return 0.55
        case .listening: return 0.42
        case .thinking: return 0.25
        default: return 0
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Canvas { context, canvasSize in
                if let hostSprite, hostMascot?.isSprite == true {
                    CantripSpriteMascotRenderer(
                        sprite: hostSprite,
                        state: effectiveState,
                        layout: .fullscreen,
                        time: 1.0,
                        audioLevel: staticVoiceLevel,
                        motion: false,
                        isAlwaysOn: false,
                        dark: true,
                        pureBlackOLED: true
                    ).draw(in: &context, size: canvasSize)
                } else if let pack = hostMascot, pack.isDynamicVector {
                    CantripDynamicMascotRenderer(
                        spec: pack.vectorSpec ?? .luma,
                        palette: Self.oledBlackPalette(from: pack.palette ?? .luma),
                        state: effectiveState,
                        layout: .fullscreen,
                        time: 1.0,
                        audioLevel: staticVoiceLevel,
                        motion: false,
                        isAlwaysOn: false
                    ).draw(in: &context, size: canvasSize)
                } else if outfit.isLuma {
                    CantripDynamicMascotRenderer(
                        spec: .luma,
                        palette: Self.oledBlackPalette(from: .luma),
                        state: effectiveState,
                        layout: .fullscreen,
                        time: 1.0,
                        audioLevel: staticVoiceLevel,
                        motion: false,
                        isAlwaysOn: false
                    ).draw(in: &context, size: canvasSize)
                } else {
                    WatchMascotRenderer(
                        mood: isMuted ? .idle : mood,
                        outfit: outfit,
                        time: 1.0,
                        level: staticVoiceLevel,
                        motion: false,
                        isMuted: isMuted,
                        isDuplexLive: isDuplexLive,
                        isAlwaysOnOLED: true
                    ).drawFullScreen(in: &context, size: canvasSize)
                }
            }
            .compositingGroup()
            .saturation(saturation)
            .opacity(opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

struct WatchSleepyPipWireframeView: View {
    var size: CGFloat = 62
    var hostMascot: CantripHostMascotSummary? = nil
    var hostSprite: CantripDecodedSpriteMascot? = nil
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.luma.rawValue

    private var usesDynamicWireframe: Bool {
        if let hostMascot, hostMascot.isDynamicVector || hostMascot.isSprite { return true }
        return (WatchMascotOutfit(rawValue: outfitRaw) ?? .luma).isLuma
    }

    var body: some View {
        Canvas { context, canvasSize in
            if let hostSprite, hostMascot?.isSprite == true {
                CantripSpriteMascotRenderer(
                    sprite: hostSprite,
                    state: .sleeping,
                    layout: .fullscreen,
                    time: 1,
                    audioLevel: 0,
                    motion: false,
                    isAlwaysOn: true,
                    dark: true
                ).draw(in: &context, size: canvasSize)
                return
            }
            if usesDynamicWireframe {
                CantripDynamicMascotRenderer(
                    spec: hostMascot?.vectorSpec ?? .luma,
                    palette: hostMascot?.palette ?? .luma,
                    state: .sleeping,
                    layout: .fullscreen,
                    time: 1,
                    audioLevel: 0,
                    motion: false,
                    isAlwaysOn: true
                ).draw(in: &context, size: canvasSize)
                return
            }
            let s = min(canvasSize.width, canvasSize.height)
            let strokeColor = Color(red: 0.56, green: 0.48, blue: 0.86).opacity(0.68)
            let accentColor = Color(red: 0.78, green: 0.68, blue: 0.42).opacity(0.65)
            let outerStyle = StrokeStyle(lineWidth: max(1.3, 0.025 * s), lineCap: .round, lineJoin: .round)
            let fineStyle = StrokeStyle(lineWidth: max(1.1, 0.020 * s), lineCap: .round, lineJoin: .round)

            func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s, y: y * s) }

            // Outer hooded bear silhouette (two round ears + circular head outline)
            for side in [-1.0, 1.0] {
                var ear = Path()
                ear.addArc(
                    center: pt(0.5 + side * 0.255, 0.275),
                    radius: 0.115 * s,
                    startAngle: .degrees(side < 0 ? 115 : -130),
                    endAngle: .degrees(side < 0 ? 310 : 65),
                    clockwise: false
                )
                context.stroke(ear, with: .color(strokeColor), style: outerStyle)
            }

            let headRect = CGRect(x: 0.155 * s, y: 0.205 * s, width: 0.69 * s, height: 0.69 * s)
            context.stroke(Path(ellipseIn: headRect), with: .color(strokeColor), style: outerStyle)

            // Subtle inner face ring
            let faceRect = CGRect(x: 0.245 * s, y: 0.315 * s, width: 0.51 * s, height: 0.47 * s)
            context.stroke(Path(ellipseIn: faceRect), with: .color(strokeColor.opacity(0.52)), style: fineStyle)

            // Tiny 4-point star outline on forehead
            var star = Path()
            let sx = 0.50 * s, sy = 0.305 * s, outerR = 0.068 * s, innerR = 0.022 * s
            for idx in 0..<8 {
                let r = idx.isMultiple(of: 2) ? outerR : innerR
                let angle = (Double(idx) / 8.0) * 2 * .pi - .pi / 2
                let p = CGPoint(x: sx + cos(angle) * r, y: sy + sin(angle) * r)
                if idx == 0 { star.move(to: p) } else { star.addLine(to: p) }
            }
            star.closeSubpath()
            context.stroke(star, with: .color(accentColor), style: fineStyle)

            // Closed curved sleepy eyes (◡ ◡)
            for cx in [0.405, 0.595] {
                var eye = Path()
                eye.move(to: pt(cx - 0.052, 0.535))
                eye.addQuadCurve(to: pt(cx + 0.052, 0.535), control: pt(cx, 0.585))
                context.stroke(eye, with: .color(strokeColor.opacity(0.88)), style: fineStyle)
            }

            // Serene tiny smile
            var mouth = Path()
            mouth.move(to: pt(0.455, 0.640))
            mouth.addQuadCurve(to: pt(0.545, 0.640), control: pt(0.50, 0.672))
            context.stroke(mouth, with: .color(strokeColor.opacity(0.76)), style: fineStyle)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact multi-bar animated audio waveform for Active Voice / Card Mode.
/// Pure SwiftUI capsule shapes (zero animated Text rasterization); respects accessibilityReduceMotion.
struct WatchAudioWaveformView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    let level: Float
    let isActive: Bool
    var tint: Color = Color(red: 0.45, green: 0.72, blue: 1.0)
    var barCount: Int = 11

    private var animates: Bool {
        isActive && !reduceMotion && scenePhase == .active
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !animates)) { timeline in
            let t = animates ? timeline.date.timeIntervalSinceReferenceDate : 0.6
            let energy = Double(min(max(level, isActive ? 0.22 : 0.08), 1.0))
            HStack(spacing: 2.5) {
                ForEach(0..<barCount, id: \.self) { idx in
                    let norm = Double(idx) / Double(max(1, barCount - 1))
                    let envelope = sin(norm * .pi)
                    let wave = 0.5 + 0.5 * sin(t * 7.5 + Double(idx) * 0.85)
                    let h = max(3.0, (4.0 + 13.0 * energy * (0.35 + 0.65 * envelope) * (0.45 + 0.55 * wave)))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color.cantripAccent, tint],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                        .frame(width: 2.5, height: h)
                }
            }
            .frame(height: 18, alignment: .center)
        }
        .accessibilityHidden(true)
    }
}
