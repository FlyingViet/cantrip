import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

/// Resolved transparent thinking-pose artwork for the macOS standalone Spotlight Launcher panel.
/// Isolates Private Local sessions from custom `MascotLibrary` host packs.
enum LauncherThinkingMascotArtwork {
    case sprite(image: CGImage, spark: CGPoint?)
    case vector(spec: MascotLibrary.VectorSpec, palette: MascotLibrary.Palette)
    case plush(outfit: String)

    static func resolve(
        library: MascotLibrary = .shared,
        privateStore: PrivateMascot.Store = PrivateMascot.Store(),
        isLocalPrivate: Bool
    ) -> Self {
        let snapshot = library.catalog()
        let activeID = snapshot.profile.activeMascotID
        let activePack = snapshot.packs.first(where: { $0.id == activeID })
        let hostHasCustomActive = activePack.map { !$0.builtIn && $0.id != "personal" } ?? false

        if !isLocalPrivate, let active = activePack, !active.builtIn, active.id != "personal" {
            if active.kind == "sprite",
               let payload = try? library.packPayload(id: active.id),
               let frameData = payload.frames["thinking"] ?? payload.frames["idle"],
               let image = decodePNG(frameData) {
                return .sprite(image: image, spark: nil)
            }
            if active.kind == "vector" {
                return .vector(
                    spec: active.vectorSpec ?? .luma,
                    palette: active.palette ?? .luma
                )
            }
        }

        if let personal = try? privateStore.snapshot(),
           activeID == "personal" || (isLocalPrivate && hostHasCustomActive) {
            if let image = decodePNG(personal.portrait) {
                return .sprite(image: image, spark: CGPoint(x: personal.sparkX, y: personal.sparkY))
            }
        }

        if !isLocalPrivate, ["starryPlush", "dinoHoodie", "pandaKitty"].contains(activeID) {
            return .plush(outfit: activeID)
        }
        if isLocalPrivate, !hostHasCustomActive, ["starryPlush", "dinoHoodie", "pandaKitty"].contains(activeID) {
            return .plush(outfit: activeID)
        }
        return .vector(spec: .luma, palette: .luma)
    }

    private static func decodePNG(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// Active mascot `.thinking` indicator for the macOS standalone Spotlight Launcher panel,
/// rendered strictly without any background fill, circle, border, or shadow.
struct LauncherMascotThinkingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var size: CGFloat = 20
    var isLocalPrivate: Bool = false
    var frameTime: TimeInterval? = nil
    var library: MascotLibrary = .shared
    var privateStore: PrivateMascot.Store = PrivateMascot.Store()
    @State private var artwork: LauncherThinkingMascotArtwork?

    private var animates: Bool { frameTime == nil && !reduceMotion }

    var body: some View {
        let resolved = artwork ?? .vector(spec: .luma, palette: .luma)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animates)) { timeline in
            let t = frameTime ?? (animates ? timeline.date.timeIntervalSinceReferenceDate : 1.0)
            let motion = animates || frameTime != nil
            Canvas { context, canvasSize in
                Self.draw(resolved, in: &context, size: canvasSize, time: t, motion: motion)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: isLocalPrivate) {
            let lib = library
            let store = privateStore
            let priv = isLocalPrivate
            let loaded = await Task.detached(priority: .userInitiated) {
                LauncherThinkingMascotArtwork.resolve(library: lib, privateStore: store, isLocalPrivate: priv)
            }.value
            artwork = loaded
        }
    }

    static func draw(
        _ artwork: LauncherThinkingMascotArtwork,
        in context: inout GraphicsContext,
        size: CGSize,
        time: TimeInterval,
        motion: Bool
    ) {
        let s = min(size.width, size.height)
        guard s > 1 else { return }
        let t = motion ? time : 1.0
        let breathe = motion ? sin(t * 2.0 * .pi / 3.2) : 0
        let tilt = motion ? 3.2 * sin(t * 2.4) : 0

        switch artwork {
        case .sprite(let image, let spark):
            let iw = CGFloat(image.width), ih = CGFloat(image.height)
            guard iw > 0, ih > 0 else { return }
            var fig = context
            fig.translateBy(x: size.width * 0.5, y: size.height * 0.54)
            fig.rotate(by: .degrees(tilt))
            fig.scaleBy(x: 1 - CGFloat(breathe) * 0.008, y: 1 + CGFloat(breathe) * 0.01)
            fig.translateBy(x: -size.width * 0.5, y: -size.height * 0.54)
            let ratio = min(size.width / iw, size.height / ih) * 0.94
            let w = iw * ratio, h = ih * ratio
            fig.draw(
                Image(decorative: image, scale: 1),
                in: CGRect(x: (size.width - w) * 0.5, y: (size.height - h) * 0.5, width: w, height: h)
            )
            if let spark {
                let c = CGPoint(x: spark.x * s, y: spark.y * s)
                let pulse = motion ? 0.8 + 0.25 * sin(t * 5) : 0.9
                drawSparkle(in: &fig, center: c, radius: s * 0.08 * CGFloat(pulse), color: Color(red: 1, green: 0.92, blue: 0.55))
            }

        case .vector(let spec, let palette):
            drawTransparentVector(spec: spec, palette: palette, in: &context, size: size, t: t, motion: motion, breathe: breathe, tilt: tilt)

        case .plush(let outfit):
            drawTransparentPlush(outfit: outfit, in: &context, size: size, t: t, motion: motion, breathe: breathe, tilt: tilt)
        }
    }

    private static func drawTransparentVector(
        spec: MascotLibrary.VectorSpec,
        palette: MascotLibrary.Palette,
        in context: inout GraphicsContext,
        size: CGSize,
        t: TimeInterval,
        motion: Bool,
        breathe: Double,
        tilt: Double
    ) {
        let s = min(size.width, size.height)
        let scale = s / 248.0
        let ox = (size.width - 210.0 * scale) * 0.5
        let oy = (size.height - 278.0 * scale) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * scale, y: oy + y * scale) }

        let primary = color(palette.primary, fallback: Color(red: 0.96, green: 0.95, blue: 1.0))
        let secondary = color(palette.secondary, fallback: Color(red: 0.49, green: 0.39, blue: 0.90))
        let accent = color(palette.accent, fallback: Color(red: 0.36, green: 0.91, blue: 0.86))
        let eye = color(palette.eye, fallback: accent)
        let ink = color(palette.ink, fallback: Color(red: 0.10, green: 0.07, blue: 0.20))

        var fig = context
        let pivot = pt(105, 152)
        fig.translateBy(x: pivot.x, y: pivot.y + CGFloat(breathe) * 2.0 * scale)
        fig.rotate(by: .degrees(tilt))
        fig.scaleBy(x: 1 - CGFloat(breathe) * 0.01, y: 1 + CGFloat(breathe) * 0.012)
        fig.translateBy(x: -pivot.x, y: -pivot.y)

        let furGrad = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [primary, secondary]),
            startPoint: pt(105, 22),
            endPoint: pt(105, 200)
        )

        if spec.earStyle == "tallFox" || spec.earStyle == "cat" || spec.earStyle == "tuftedOwl" {
            for side in [-1.0 as CGFloat, 1.0] {
                var outer = Path()
                outer.move(to: pt(105 + side * 72, 106))
                outer.addQuadCurve(to: pt(105 + side * 69, 24), control: pt(105 + side * 90, 42))
                outer.addQuadCurve(to: pt(105 + side * 20, 80), control: pt(105 + side * 40, 38))
                outer.closeSubpath()
                fig.fill(outer, with: furGrad)
                var inner = Path()
                inner.move(to: pt(105 + side * 62, 94))
                inner.addQuadCurve(to: pt(105 + side * 62, 42), control: pt(105 + side * 74, 58))
                inner.addQuadCurve(to: pt(105 + side * 32, 80), control: pt(105 + side * 46, 52))
                inner.closeSubpath()
                fig.fill(inner, with: .color(accent))
            }
        } else if spec.earStyle == "antenna" {
            var stem = Path()
            stem.move(to: pt(105, 68))
            stem.addLine(to: pt(105, 34))
            fig.stroke(stem, with: .color(secondary), style: StrokeStyle(lineWidth: 5 * scale, lineCap: .round))
            let orb = pt(105, 28)
            fig.fill(Path(ellipseIn: CGRect(x: orb.x - 9 * scale, y: orb.y - 9 * scale, width: 18 * scale, height: 18 * scale)), with: .color(accent))
        }

        // Body
        if spec.archetype != "visorBot" && spec.archetype != "orb" {
            var body = Path()
            body.move(to: pt(52, 182))
            body.addCurve(to: pt(105, 250), control1: pt(46, 232), control2: pt(68, 250))
            body.addCurve(to: pt(158, 182), control1: pt(142, 250), control2: pt(164, 232))
            body.closeSubpath()
            fig.fill(body, with: .color(secondary))
        }

        // Head
        var head = Path()
        head.move(to: pt(28, 134))
        head.addCurve(to: pt(105, 66), control1: pt(28, 82), control2: pt(62, 66))
        head.addCurve(to: pt(182, 134), control1: pt(148, 66), control2: pt(182, 82))
        head.addCurve(to: pt(105, 198), control1: pt(182, 174), control2: pt(146, 196))
        head.addCurve(to: pt(28, 134), control1: pt(64, 196), control2: pt(28, 174))
        head.closeSubpath()
        fig.fill(head, with: furGrad)

        // Forehead rune
        var rune = Path()
        rune.move(to: pt(105, 82))
        rune.addLine(to: pt(111, 93))
        rune.addLine(to: pt(105, 102))
        rune.addLine(to: pt(99, 93))
        rune.closeSubpath()
        fig.fill(rune, with: .color(accent))

        // Thinking eyes (glancing upward thoughtfully)
        let gx = 4.0 * scale
        let gy = (-4.5 + (motion ? 1.0 * sin(t * 3.0) : 0)) * scale
        for ex in [72.0 as CGFloat, 138.0] {
            let c = pt(ex, 134)
            fig.fill(Path(ellipseIn: CGRect(x: c.x - 15 * scale, y: c.y - 18 * scale, width: 30 * scale, height: 36 * scale)), with: .color(ink))
            fig.fill(Path(ellipseIn: CGRect(x: c.x - 10 * scale + gx * 0.4, y: c.y - 12 * scale + gy * 0.4, width: 20 * scale, height: 24 * scale)), with: .color(eye))
            fig.fill(Path(ellipseIn: CGRect(x: c.x - 5.5 * scale + gx, y: c.y - 5.5 * scale + gy, width: 11 * scale, height: 11 * scale)), with: .color(ink))
            fig.fill(Path(ellipseIn: CGRect(x: c.x + 2 * scale, y: c.y - 11 * scale, width: 7 * scale, height: 7 * scale)), with: .color(.white))
        }

        // Tail
        var tail = Path()
        tail.move(to: pt(38, 232))
        tail.addCurve(to: pt(178, 228), control1: pt(64, 206), control2: pt(150, 212))
        tail.addCurve(to: pt(38, 232), control1: pt(160, 254), control2: pt(70, 256))
        tail.closeSubpath()
        fig.fill(tail, with: .color(accent))

        // Thinking sparkles
        for (x, y, phase) in [(32.0 as CGFloat, 86.0 as CGFloat, 0.0), (178.0, 88.0, 1.8)] {
            let p = motion ? max(0, sin(t * 3.5 + phase)) : 0.85
            if p > 0.1 {
                drawSparkle(in: &context, center: pt(x, y), radius: 9.0 * scale * CGFloat(p), color: accent.opacity(0.95))
            }
        }
    }

    private static func drawTransparentPlush(
        outfit: String,
        in context: inout GraphicsContext,
        size: CGSize,
        t: TimeInterval,
        motion: Bool,
        breathe: Double,
        tilt: Double
    ) {
        let s = min(size.width, size.height)
        let isDino = outfit == "dinoHoodie"
        let isCat = outfit == "pandaKitty"
        let hoodColor: Color = isDino
            ? Color(red: 0.39, green: 0.75, blue: 0.37)
            : isCat ? Color(red: 0.95, green: 0.95, blue: 0.97)
            : Color(red: 0.67, green: 0.55, blue: 0.95)
        let faceColor: Color = isCat
            ? Color(red: 0.72, green: 0.76, blue: 0.83)
            : Color(red: 0.99, green: 0.91, blue: 0.85)
        let ink = Color(red: 0.16, green: 0.12, blue: 0.24)

        var fig = context
        fig.translateBy(x: 0.5 * s, y: 0.88 * s)
        fig.rotate(by: .degrees(tilt))
        fig.scaleBy(x: 1 - CGFloat(breathe) * 0.008, y: 1 + CGFloat(breathe) * 0.015)
        fig.translateBy(x: -0.5 * s, y: -0.88 * s)

        if isCat {
            for cx in [0.27, 0.73] {
                fig.fill(Path(ellipseIn: CGRect(x: (cx - 0.10) * s, y: 0.12 * s, width: 0.20 * s, height: 0.20 * s)), with: .color(Color(red: 0.16, green: 0.16, blue: 0.20)))
            }
        }
        // Rounded plush hood with self-contained bottom curve (no background, no flat crop)
        let hood = Path(roundedRect: CGRect(x: 0.12 * s, y: 0.18 * s, width: 0.76 * s, height: 0.78 * s), cornerRadius: 0.36 * s)
        fig.fill(hood, with: .color(hoodColor))
        fig.fill(Path(ellipseIn: CGRect(x: 0.27 * s, y: 0.37 * s, width: 0.46 * s, height: 0.40 * s)), with: .color(faceColor))
        // Thinking eyes looking up-right
        for cx in [0.43, 0.59] {
            fig.fill(Path(ellipseIn: CGRect(x: (cx - 0.032) * s, y: 0.51 * s, width: 0.064 * s, height: 0.08 * s)), with: .color(ink))
            fig.fill(Path(ellipseIn: CGRect(x: (cx - 0.006) * s, y: 0.52 * s, width: 0.022 * s, height: 0.022 * s)), with: .color(.white))
        }
        // Star pin or sparkle
        let p = motion ? max(0.3, sin(t * 3.0)) : 0.85
        drawSparkle(in: &context, center: CGPoint(x: 0.82 * s, y: 0.18 * s), radius: 0.08 * s * CGFloat(p), color: Color(red: 1.0, green: 0.82, blue: 0.34))
    }

    private static func drawSparkle(in context: inout GraphicsContext, center: CGPoint, radius: CGFloat, color: Color) {
        var star = Path()
        for i in 0..<8 {
            let r = i.isMultiple(of: 2) ? radius : radius * 0.32
            let a = Double(i) * .pi / 4.0
            let pt = CGPoint(x: center.x + CGFloat(cos(a)) * r, y: center.y + CGFloat(sin(a)) * r)
            if i == 0 { star.move(to: pt) } else { star.addLine(to: pt) }
        }
        star.closeSubpath()
        context.fill(star, with: .color(color))
    }

    private static func color(_ hex: String, fallback: Color) -> Color {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return fallback }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}
