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
        case .idle: return "Tap Pip to talk"
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking"
        case .waitingForApproval: return "Needs approval"
        case .celebrating: return "Done!"
        case .error: return "Tap to retry"
        }
    }
}

enum WatchMascotOutfit: String, CaseIterable, Identifiable {
    case starryPlush
    case dinoHoodie
    case pandaKitty

    static let storageKey = "cantrip.mascot.outfit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .starryPlush: return "Starry Plush"
        case .dinoHoodie: return "Dino Hoodie"
        case .pandaKitty: return "Panda Kitty"
        }
    }

    var isCat: Bool { self == .pandaKitty }

    struct Palette {
        let background: [Color]
        let hood: [Color]
        let recess: Color
        let paw: [Color]
        let accent: Color
    }

    var palette: Palette {
        switch self {
        case .starryPlush:
            return Palette(
                background: [Color(red: 0.28, green: 0.22, blue: 0.46), Color(red: 0.14, green: 0.10, blue: 0.24)],
                hood: [Color(red: 0.86, green: 0.79, blue: 1.0), Color(red: 0.67, green: 0.55, blue: 0.95),
                       Color(red: 0.48, green: 0.35, blue: 0.83)],
                recess: Color(red: 0.34, green: 0.22, blue: 0.64),
                paw: [Color(red: 0.84, green: 0.76, blue: 1.0), Color(red: 0.70, green: 0.59, blue: 0.97)],
                accent: Color(red: 0.64, green: 0.50, blue: 1.0)
            )
        case .dinoHoodie:
            return Palette(
                background: [Color(red: 0.16, green: 0.34, blue: 0.22), Color(red: 0.08, green: 0.18, blue: 0.12)],
                hood: [Color(red: 0.64, green: 0.90, blue: 0.52), Color(red: 0.39, green: 0.75, blue: 0.37),
                       Color(red: 0.22, green: 0.55, blue: 0.27)],
                recess: Color(red: 0.12, green: 0.38, blue: 0.18),
                paw: [Color(red: 0.60, green: 0.87, blue: 0.50), Color(red: 0.40, green: 0.72, blue: 0.38)],
                accent: Color(red: 0.36, green: 0.82, blue: 0.46)
            )
        case .pandaKitty:
            return Palette(
                background: [Color(red: 0.20, green: 0.32, blue: 0.24), Color(red: 0.10, green: 0.16, blue: 0.12)],
                hood: [.white, Color(red: 0.95, green: 0.95, blue: 0.97), Color(red: 0.80, green: 0.81, blue: 0.85)],
                recess: Color(red: 0.20, green: 0.21, blue: 0.26),
                paw: [Color(red: 0.30, green: 0.30, blue: 0.34), Color(red: 0.12, green: 0.12, blue: 0.16)],
                accent: Color(red: 0.92, green: 0.54, blue: 0.20)
            )
        }
    }
}

/// Interactive Muse-style animated Pip mascot button on Apple Watch.
struct WatchMascotView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.starryPlush.rawValue

    let mood: WatchMascotMood
    let level: Float
    var size: CGFloat = 92
    var compactHalo: Bool = false
    var frameTime: TimeInterval? = nil

    private var outfit: WatchMascotOutfit {
        WatchMascotOutfit(rawValue: outfitRaw) ?? .starryPlush
    }

    private var animates: Bool {
        frameTime == nil && !reduceMotion && scenePhase == .active
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !animates)) { timeline in
            let time = frameTime ?? (animates ? timeline.date.timeIntervalSinceReferenceDate : 1.0)
            let clampedLevel = CGFloat(min(max(level, 0), 1))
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
                    WatchMascotRenderer(
                        mood: mood,
                        outfit: outfit,
                        time: time,
                        level: Double(clampedLevel),
                        motion: animates || frameTime != nil
                    ).draw(in: &context, size: canvasSize)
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

    private static let ink = Color(red: 0.15, green: 0.11, blue: 0.22)

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let s = min(size.width, size.height)
        let palette = outfit.palette
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s, y: y * s) }
        func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) -> Path {
            Path(ellipseIn: CGRect(x: (x - rx) * s, y: (y - ry) * s, width: rx * 2 * s, height: ry * 2 * s))
        }

        // Background disc
        context.fill(
            Path(ellipseIn: CGRect(x: 0, y: 0, width: s, height: s)),
            with: .radialGradient(
                Gradient(colors: palette.background),
                center: p(0.36, 0.28),
                startRadius: 0,
                endRadius: 0.78 * s
            )
        )

        let t = motion ? time : 1.0
        let breathe = motion ? sin(t * 2 * .pi / 3.0) : 0
        let hop: Double = mood == .celebrating && motion ? abs(sin(t * 7)) * 0.065 : 0
        let tilt: Double = switch mood {
        case .idle: 1.5 * sin(t * 2 * .pi / 6.5)
        case .listening: 6.5 + 2.0 * sin(t * 2.8)
        case .thinking: 4.5 * sin(t * 2.4)
        case .speaking: 2.2 * sin(t * 3.8)
        case .waitingForApproval: -8.0 + 2.0 * sin(t * 2.2)
        case .celebrating: 4.0 * sin(t * 6.0)
        case .error: -5.0 + sin(t * 1.6)
        }

        var figure = context
        figure.translateBy(x: 0.5 * s, y: 0.96 * s)
        figure.rotate(by: .degrees(motion ? tilt : 0))
        figure.scaleBy(x: 1 - breathe * 0.01, y: 1 + breathe * 0.02)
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
        figure.stroke(hood, with: .color(.white.opacity(0.32)), lineWidth: 0.016 * s)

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

        // Rosy cheeks
        for x in [0.365, 0.635] {
            figure.fill(
                oval(x, 0.618, 0.042, 0.025),
                with: .color(Color(red: 1.0, green: 0.50, blue: 0.62).opacity(0.55))
            )
        }

        // Eyes
        drawEyes(&figure, s: s, t: t)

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
        drawMouth(&figure, s: s, t: t)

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
        drawMoodAccents(&context, s: s, t: t)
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

    private func drawEyes(_ context: inout GraphicsContext, s: CGFloat, t: Double) {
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
            let closed = motion && blinkPhase > 4.35 && mood == .idle
            if closed {
                var dash = Path()
                dash.move(to: CGPoint(x: (x - 0.028) * s, y: y * s))
                dash.addLine(to: CGPoint(x: (x + 0.028) * s, y: y * s))
                context.stroke(dash, with: .color(Self.ink), style: line)
                continue
            }
            let (gx, gy, scale): (Double, Double, Double) = switch mood {
            case .thinking: (0.7, -0.8 + 0.15 * sin(t * 3), 1.0)
            case .listening: (-0.15, 0.0, 1.15)
            case .waitingForApproval: (0.35, -0.3, 1.18)
            case .error: (0.0, -0.15, 0.94)
            case .speaking: (0.0, 0.08, 1.05)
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
            // Eye sparkle highlight
            context.fill(
                Path(ellipseIn: CGRect(x: (cx - 0.004) * s, y: (cy - ry * 0.72) * s, width: 0.021 * s, height: 0.021 * s)),
                with: .color(.white.opacity(0.95))
            )
        }
    }

    private func drawMouth(_ context: inout GraphicsContext, s: CGFloat, t: Double) {
        let line = StrokeStyle(lineWidth: 0.016 * s, lineCap: .round)
        switch mood {
        case .speaking:
            let bounce = motion ? (0.35 + 0.65 * max(level, abs(sin(t * 9.5)) * 0.7)) : 0.6
            let ry = 0.008 + 0.020 * bounce
            context.fill(
                Path(ellipseIn: CGRect(x: 0.478 * s, y: (0.620 - ry) * s, width: 0.044 * s, height: ry * 2 * s)),
                with: .color(Color(red: 0.48, green: 0.20, blue: 0.32))
            )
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

    private func drawMoodAccents(_ context: inout GraphicsContext, s: CGFloat, t: Double) {
        switch mood {
        case .thinking, .celebrating:
            let spots = [(0.80, 0.18, 0.0), (0.88, 0.35, 2.0), (0.18, 0.22, 4.0)]
            for (x, y, phase) in spots {
                let pulse = motion ? max(0.15, 0.5 + 0.5 * sin(t * 3.8 + phase)) : 0.85
                var sp = context
                sp.translateBy(x: x * s, y: y * s)
                sp.scaleBy(x: pulse, y: pulse)
                sp.fill(
                    Self.starPath(points: 4, outer: 0.048 * s, inner: 0.015 * s),
                    with: .color(Color(red: 1.0, green: 0.84, blue: 0.36))
                )
            }
        case .listening:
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
            let bx = 0.81 * s, by = (0.20 + bounce) * s, br = 0.11 * s
            context.fill(
                Path(ellipseIn: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)),
                with: .color(Color(red: 1.0, green: 0.68, blue: 0.16))
            )
            var bar = Path()
            bar.move(to: CGPoint(x: bx, y: by - br * 0.52))
            bar.addLine(to: CGPoint(x: bx, y: by + br * 0.10))
            context.stroke(bar, with: .color(.black), style: StrokeStyle(lineWidth: 0.028 * s, lineCap: .round))
            let dotR = 0.017 * s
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
struct WatchSleepyPipWireframeView: View {
    var size: CGFloat = 62

    var body: some View {
        Canvas { context, canvasSize in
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
