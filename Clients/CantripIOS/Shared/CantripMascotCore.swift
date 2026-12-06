import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Shared cross-platform mascot core compiled by Cantrip iOS, CantripWatch, CantripGatewayMac,
// CantripHomeWindow, and CantripFamiliar.
//
// Provides:
//   1. Host-synced mascot profile & dynamic multi-pack models (vector + multi-state sprite packs)
//   2. Concept C ("Luma" — Luminous Spirit Fox Familiar) full-screen & avatar SwiftUI Canvas renderer
//   3. Parametric dynamic vector pack renderer + multi-state sprite pack renderer (both full-screen
//      edge-to-edge OLED for Apple Watch + AOD and circular avatar mode for Cantrip clients)

// MARK: - Host-Synced Models

struct CantripHostMascotProfile: Codable, Equatable, Sendable {
    var name: String
    var activeMascotID: String
    var updatedAt: TimeInterval
    var revision: String

    static let defaultProfile = CantripHostMascotProfile(
        name: "Pip",
        activeMascotID: "luma",
        updatedAt: 0,
        revision: ""
    )

    static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .joined(separator: " ")
        return trimmed.isEmpty ? "Pip" : String(trimmed.prefix(20))
    }
}

struct CantripHostMascotPalette: Codable, Equatable, Sendable {
    let bgTop: String
    let bgBottom: String
    let primary: String
    let secondary: String
    let accent: String
    let eye: String
    let cheek: String
    let ink: String

    static let luma = CantripHostMascotPalette(
        bgTop: "#192842",
        bgBottom: "#000000",
        primary: "#F5F1FF",
        secondary: "#7C63E6",
        accent: "#5CE8DC",
        eye: "#5CE8DC",
        cheek: "#FF7EB3",
        ink: "#181233"
    )

    func color(_ hex: String, fallback: Color = .white) -> Color {
        Self.parseHex(hex) ?? fallback
    }

    static func parseHex(_ hex: String) -> Color? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.hasPrefix("#") else { return nil }
        let body = String(cleaned.dropFirst())
        guard body.count == 6 || body.count == 8, let raw = UInt64(body, radix: 16) else { return nil }
        if body.count == 6 {
            let r = Double((raw >> 16) & 0xFF) / 255.0
            let g = Double((raw >> 8) & 0xFF) / 255.0
            let b = Double(raw & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b)
        } else {
            let r = Double((raw >> 24) & 0xFF) / 255.0
            let g = Double((raw >> 16) & 0xFF) / 255.0
            let b = Double((raw >> 8) & 0xFF) / 255.0
            let a = Double(raw & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b, opacity: a)
        }
    }
}

struct CantripHostMascotVectorSpec: Codable, Equatable, Sendable {
    let archetype: String
    let earStyle: String
    let eyeStyle: String
    let tailStyle: String
    let markStyle: String
    let accessory: String

    static let luma = CantripHostMascotVectorSpec(
        archetype: "spiritFox",
        earStyle: "tallFox",
        eyeStyle: "luminous",
        tailStyle: "waveFox",
        markStyle: "diamondRune",
        accessory: "none"
    )
}

struct CantripHostMascotSummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let summary: String
    let kind: String
    let builtIn: Bool
    let revision: String
    let aspectMode: String
    let sparkX: Double
    let sparkY: Double
    let palette: CantripHostMascotPalette?
    let vectorSpec: CantripHostMascotVectorSpec?
    let availableStates: [String]
    let prompt: String?

    var isDynamicVector: Bool { kind == "vector" && palette != nil && vectorSpec != nil }
    var isSprite: Bool { kind == "sprite" }

    static let lumaSummary = CantripHostMascotSummary(
        id: "luma",
        title: "Luma",
        summary: "Luminous spirit-fox familiar with glowing cyan ears and sound-wave tail",
        kind: "vector",
        builtIn: true,
        revision: "builtin-luma-v2",
        aspectMode: "fullscreen",
        sparkX: 0.5,
        sparkY: 0.34,
        palette: .luma,
        vectorSpec: .luma,
        availableStates: ["idle", "blink", "listening", "thinking", "speaking", "sleeping"],
        prompt: nil
    )
}

struct CantripHostMascotCatalog: Codable, Equatable, Sendable {
    let profile: CantripHostMascotProfile
    let catalogRevision: String
    let packs: [CantripHostMascotSummary]
}

struct CantripHostMascotPackPayload: Codable, Equatable, Sendable {
    let version: Int
    let id: String
    let title: String
    let summary: String
    let kind: String
    let builtIn: Bool
    let revision: String
    let aspectMode: String
    let sparkX: Double
    let sparkY: Double
    let palette: CantripHostMascotPalette?
    let vectorSpec: CantripHostMascotVectorSpec?
    let frames: [String: Data]
    let prompt: String?
}

enum CantripHostMascotStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case editorial
    case comic
    case anime
    case pixel
    case cyberpunk
    case retro
    case geometric
    case chibi
    case plush
    case minimal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Any Style"
        case .editorial: return "Editorial"
        case .comic: return "Comic"
        case .anime: return "Anime"
        case .pixel: return "Pixel Art"
        case .cyberpunk: return "Cyberpunk"
        case .retro: return "Retro"
        case .geometric: return "Geometric"
        case .chibi: return "Chibi"
        case .plush: return "Plush"
        case .minimal: return "Minimal"
        }
    }

    var systemImage: String {
        switch self {
        case .auto: return "sparkles"
        case .editorial: return "paintbrush.pointed.fill"
        case .comic: return "burst.fill"
        case .anime: return "star.fill"
        case .pixel: return "square.grid.3x3.fill"
        case .cyberpunk: return "bolt.fill"
        case .retro: return "gamecontroller.fill"
        case .geometric: return "hexagon.fill"
        case .chibi: return "face.smiling"
        case .plush: return "teddybear.fill"
        case .minimal: return "circle.grid.2x2"
        }
    }
}

struct CantripHostMascotGenerateResponse: Codable, Equatable, Sendable {
    let pack: CantripHostMascotSummary
    let catalog: CantripHostMascotCatalog
    let generator: String?
    let model: String?
    let fallbackReason: String?
}

struct CantripHostMascotImportResponse: Codable, Equatable, Sendable {
    let pack: CantripHostMascotSummary
    let catalog: CantripHostMascotCatalog
    let removedBackground: Bool
}

/// Decoded in-memory multi-state sprite pack ready for real-time Canvas drawing on iOS, Mac, and Watch.
final class CantripDecodedSpriteMascot: @unchecked Sendable {
    let id: String
    let revision: String
    let spark: CGPoint
    let palette: CantripHostMascotPalette?
    let frames: [String: CGImage]

    init?(payload: CantripHostMascotPackPayload) {
        guard payload.kind == "sprite" else { return nil }
        var decoded: [String: CGImage] = [:]
        for (state, data) in payload.frames {
            guard (1...2_000_000).contains(data.count),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  CGImageSourceGetCount(source) == 1,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                continue
            }
            decoded[state] = image
        }
        guard decoded["idle"] != nil else { return nil }
        self.id = payload.id
        self.revision = payload.revision
        self.spark = CGPoint(x: min(max(payload.sparkX, 0), 1), y: min(max(payload.sparkY, 0), 1))
        self.palette = payload.palette
        self.frames = decoded
    }

    func frame(for state: CantripDynamicMascotState, blinking: Bool) -> CGImage? {
        if blinking, let blink = frames["blink"] { return blink }
        switch state {
        case .sleeping: return frames["sleeping"] ?? frames["blink"] ?? frames["idle"]
        case .listening: return frames["listening"] ?? frames["idle"]
        case .thinking, .searching, .working, .writing: return frames["thinking"] ?? frames["idle"]
        case .speaking: return frames["speaking"] ?? frames["idle"]
        case .idle, .curious, .concerned: return frames["idle"]
        }
    }
}

// MARK: - Unified Rendering Pose & Layout

enum CantripDynamicMascotState: String, Equatable, CaseIterable, Sendable {
    case idle
    case listening
    case thinking
    case searching
    case working
    case writing
    case speaking
    case curious
    case concerned
    case sleeping

    var isActiveVoice: Bool {
        self == .listening || self == .thinking || self == .speaking
    }

    var isBusy: Bool {
        switch self {
        case .thinking, .searching, .working, .writing: return true
        default: return false
        }
    }
}

enum CantripDynamicMascotLayout: Equatable, Sendable {
    /// Edge-to-edge full-screen companion (Watch Ultra 410×502 / Watch 46mm / Full-Screen Voice).
    case fullscreen
    /// Circular/square portrait badge (Cantrip Home header, sidebar, customization grid).
    case avatar
}

// MARK: - Concept C ("Luma") + Parametric Dynamic Vector & Sprite Renderer

struct CantripDynamicMascotRenderer {
    let spec: CantripHostMascotVectorSpec
    let palette: CantripHostMascotPalette
    let state: CantripDynamicMascotState
    let layout: CantripDynamicMascotLayout
    let time: TimeInterval
    let audioLevel: Double
    let motion: Bool
    let isAlwaysOn: Bool
    let celebration: TimeInterval?

    init(
        spec: CantripHostMascotVectorSpec = .luma,
        palette: CantripHostMascotPalette = .luma,
        state: CantripDynamicMascotState = .idle,
        layout: CantripDynamicMascotLayout = .fullscreen,
        time: TimeInterval = 1,
        audioLevel: Double = 0,
        motion: Bool = true,
        isAlwaysOn: Bool = false,
        celebration: TimeInterval? = nil
    ) {
        self.spec = spec
        self.palette = palette
        self.state = state
        self.layout = layout
        self.time = time
        self.audioLevel = min(max(audioLevel, 0), 1)
        self.motion = motion
        self.isAlwaysOn = isAlwaysOn
        self.celebration = celebration
    }

    /// Reference coordinate box matching Concept C's exact Watch Ultra proportions (210 × 262).
    private static let refW: CGFloat = 210
    private static let refH: CGFloat = 262

    func draw(in context: inout GraphicsContext, size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }

        if isAlwaysOn {
            drawAlwaysOnWireframe(in: &context, size: size)
            return
        }

        let bgTop = palette.color(palette.bgTop, fallback: Color(red: 0.1, green: 0.16, blue: 0.26))
        let bgBottom = palette.color(palette.bgBottom, fallback: .black)

        // 1. Background fill (pure edge-to-edge OLED radial glow for fullscreen, crisp circle for avatar)
        if layout == .avatar {
            let s = min(size.width, size.height)
            let circle = Path(ellipseIn: CGRect(x: (size.width - s) * 0.5, y: (size.height - s) * 0.5, width: s, height: s))
            context.clip(to: circle)
        }
        context.fill(
            Path(CGRect(origin: .zero, size: size)),
            with: .radialGradient(
                Gradient(colors: [bgTop, bgTop.opacity(0.45), bgBottom]),
                center: CGPoint(x: size.width * 0.5, y: size.height * 0.52),
                startRadius: 0,
                endRadius: max(size.width, size.height) * 0.72
            )
        )

        // Map reference 210×262 design box cleanly into target canvas
        let scale: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat
        if layout == .fullscreen {
            scale = min(size.width / Self.refW, size.height / Self.refH) * 0.99
            offsetX = (size.width - Self.refW * scale) * 0.5
            offsetY = (size.height - Self.refH * scale) * 0.5 + size.height * 0.032
        } else {
            let s = min(size.width, size.height)
            scale = s / 218.0
            offsetX = (size.width - Self.refW * scale) * 0.5
            offsetY = (size.height - Self.refH * scale) * 0.5 - s * 0.02
        }

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: offsetX + x * scale, y: offsetY + y * scale)
        }

        let t = motion ? time : 1.0
        let breathe = motion ? sin(t * 2.0 * .pi / (state == .sleeping ? 4.8 : 3.2)) : 0
        let hop: CGFloat = {
            guard motion, let c = celebration, c >= 0, c < 1.2 else { return 0 }
            return CGFloat(abs(sin(c / 1.2 * 2 * .pi)) * 10.0)
        }()
        let tiltDeg: Double = {
            guard motion else { return 0 }
            switch state {
            case .thinking: return 3.2 * sin(t * 2.4)
            case .searching: return 2.8 * sin(t * 2.2)
            case .listening: return 2.4 + 1.2 * sin(t * 2.0)
            case .speaking: return 1.8 * sin(t * 3.4)
            case .curious: return -5.5
            case .concerned: return -2.5
            case .sleeping: return 3.5
            default: return 1.2 * sin(t * 0.9)
            }
        }()

        let primary = palette.color(palette.primary, fallback: Color(red: 0.96, green: 0.95, blue: 1.0))
        let secondary = palette.color(palette.secondary, fallback: Color(red: 0.49, green: 0.39, blue: 0.90))
        let accent = palette.color(palette.accent, fallback: Color(red: 0.36, green: 0.91, blue: 0.86))
        let eyeColor = palette.color(palette.eye, fallback: accent)
        let cheekColor = palette.color(palette.cheek, fallback: Color(red: 1.0, green: 0.50, blue: 0.70))
        let ink = palette.color(palette.ink, fallback: Color(red: 0.10, green: 0.07, blue: 0.20))

        let midFur = Color(
            red: 0.79, green: 0.73, blue: 1.0
        )
        let furColors: [Color] = spec.archetype == "spiritFox" && palette == .luma
            ? [primary, midFur, secondary]
            : [primary, primary.opacity(0.88), secondary]

        // 2. Ambient voice aura behind mascot during active voice or busy states
        if state.isActiveVoice || state.isBusy {
            let pulse = motion ? (0.14 + 0.16 * audioLevel + 0.05 * sin(t * 4.0)) : 0.18
            let auraCenter = pt(105, 130)
            let rx = (94 + CGFloat(audioLevel) * 14) * scale
            let ry = (104 + CGFloat(audioLevel) * 14) * scale
            context.fill(
                Path(ellipseIn: CGRect(x: auraCenter.x - rx, y: auraCenter.y - ry, width: rx * 2, height: ry * 2)),
                with: .radialGradient(
                    Gradient(colors: [accent.opacity(pulse), secondary.opacity(pulse * 0.45), .clear]),
                    center: auraCenter,
                    startRadius: 0,
                    endRadius: max(rx, ry)
                )
            )
        }

        // Animated figure transform
        var fig = context
        let pivot = pt(105, 152)
        fig.translateBy(x: pivot.x, y: pivot.y - hop * scale + CGFloat(breathe) * 2.2 * scale)
        fig.rotate(by: .degrees(tiltDeg))
        fig.scaleBy(x: 1.0 - CGFloat(breathe) * 0.01, y: 1.0 + CGFloat(breathe) * 0.012)
        fig.translateBy(x: -pivot.x, y: -pivot.y)

        let furGrad = GraphicsContext.Shading.linearGradient(
            Gradient(colors: furColors),
            startPoint: pt(105, 22),
            endPoint: pt(105, 200)
        )
        let earInGrad = GraphicsContext.Shading.linearGradient(
            Gradient(colors: state.isActiveVoice ? [accent, accent.opacity(0.75)] : [accent, secondary]),
            startPoint: pt(105, 32),
            endPoint: pt(105, 96)
        )

        // 3. Back accessory / halo / wings
        if spec.tailStyle == "wings" {
            drawWings(&fig, pt: pt, scale: scale, primary: primary, secondary: secondary, accent: accent, t: t)
        } else if spec.tailStyle == "halo" || spec.accessory == "halo" {
            drawHalo(&fig, pt: pt, scale: scale, accent: accent, t: t)
        }

        // 4. Ears / Antennae (Concept C tall fox ears hug the Watch Ultra top corners!)
        drawEars(&fig, pt: pt, scale: scale, furGrad: furGrad, earInGrad: earInGrad, accent: accent, secondary: secondary, t: t)

        // 5. Torso & chest ruff
        drawBody(&fig, pt: pt, scale: scale, primary: primary, secondary: secondary, accent: accent, ink: ink)

        // 6. Head silhouette per archetype
        drawHead(&fig, pt: pt, scale: scale, furGrad: furGrad, primary: primary, secondary: secondary, accent: accent, ink: ink)

        // 7. Forehead rune / mark (Concept C cyan diamond rune!)
        drawForeheadMark(&fig, pt: pt, scale: scale, accent: accent, t: t)

        // 8. Eyes (luminous open, natural blink, happy speaking arches, sleeping curves)
        drawEyes(&fig, pt: pt, scale: scale, eyeColor: eyeColor, accent: accent, ink: ink, t: t)

        // 9. Nose, cheeks, and reactive mouth
        drawMouthAndCheeks(&fig, pt: pt, scale: scale, cheekColor: cheekColor, accent: accent, ink: ink, t: t)

        // 10. Optional accessories (crown, glasses, scarf, leaf)
        drawAccessory(&fig, pt: pt, scale: scale, accent: accent, secondary: secondary, ink: ink)

        // 11. Luminous curling tail / sound-wave tail along bottom (Concept C signature!)
        drawTailOrWave(&fig, pt: pt, scale: scale, primary: primary, secondary: secondary, accent: accent, t: t)

        // 12. Crisp per-mood visual accents (makes all 10 Cantrip moods distinctly legible in avatar & fullscreen)
        drawMoodAccents(&context, pt: pt, scale: scale, accent: accent, secondary: secondary, t: t)

        // 13. Subtle top-edge OLED clock contrast scrim in Watch fullscreen mode so the white watchOS clock
        // always stays crisp above bright ears without washing out the mascot.
        if layout == .fullscreen {
            let scrimHeight = size.height * 0.20
            context.fill(
                Path(CGRect(x: 0, y: 0, width: size.width, height: scrimHeight)),
                with: .linearGradient(
                    Gradient(colors: [Color.black.opacity(0.62), Color.black.opacity(0.18), .clear]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: scrimHeight)
                )
            )
        }
    }

    // MARK: - Anatomy Helpers

    private func drawEars(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        furGrad: GraphicsContext.Shading,
        earInGrad: GraphicsContext.Shading,
        accent: Color,
        secondary: Color,
        t: TimeInterval
    ) {
        let lift: CGFloat = state.isActiveVoice ? -5.0 - CGFloat(audioLevel) * 3.0 : 0
        let twitch: CGFloat = motion ? CGFloat(sin(t * 2.1)) * (state == .listening ? 2.4 : 0.9) : 0

        switch spec.earStyle {
        case "tallFox":
            // Exact Concept C tall glowing fox ears hugging Watch Ultra top corners (clock sits cleanly between!)
            var leftOuter = Path()
            leftOuter.move(to: pt(30, 106))
            leftOuter.addQuadCurve(to: pt(35 - twitch, 20 + lift), control: pt(13, 38 + lift))
            leftOuter.addQuadCurve(to: pt(86, 82), control: pt(66, 34 + lift))
            leftOuter.closeSubpath()
            fig.fill(leftOuter, with: furGrad)

            var leftInner = Path()
            leftInner.move(to: pt(39, 93))
            leftInner.addQuadCurve(to: pt(41 - twitch * 0.6, 35 + lift), control: pt(28, 47 + lift))
            leftInner.addQuadCurve(to: pt(74, 81), control: pt(60, 45 + lift))
            leftInner.closeSubpath()
            fig.fill(leftInner, with: earInGrad)

            var rightOuter = Path()
            rightOuter.move(to: pt(180, 106))
            rightOuter.addQuadCurve(to: pt(175 + twitch, 20 + lift), control: pt(197, 38 + lift))
            rightOuter.addQuadCurve(to: pt(124, 82), control: pt(144, 34 + lift))
            rightOuter.closeSubpath()
            fig.fill(rightOuter, with: furGrad)

            var rightInner = Path()
            rightInner.move(to: pt(171, 93))
            rightInner.addQuadCurve(to: pt(169 + twitch * 0.6, 35 + lift), control: pt(182, 47 + lift))
            rightInner.addQuadCurve(to: pt(136, 81), control: pt(150, 45 + lift))
            rightInner.closeSubpath()
            fig.fill(rightInner, with: earInGrad)

        case "cat":
            for side in [-1.0 as CGFloat, 1.0] {
                var outer = Path()
                outer.move(to: pt(105 + side * 68, 104))
                outer.addQuadCurve(to: pt(105 + side * 66, 38 + lift), control: pt(105 + side * 80, 62 + lift))
                outer.addQuadCurve(to: pt(105 + side * 22, 78), control: pt(105 + side * 42, 46 + lift))
                outer.closeSubpath()
                fig.fill(outer, with: furGrad)

                var inner = Path()
                inner.move(to: pt(105 + side * 60, 94))
                inner.addQuadCurve(to: pt(105 + side * 60, 50 + lift), control: pt(105 + side * 68, 66 + lift))
                inner.addQuadCurve(to: pt(105 + side * 32, 78), control: pt(105 + side * 45, 56 + lift))
                inner.closeSubpath()
                fig.fill(inner, with: earInGrad)
            }

        case "tuftedOwl":
            for side in [-1.0 as CGFloat, 1.0] {
                var tuft = Path()
                tuft.move(to: pt(105 + side * 42, 78))
                tuft.addQuadCurve(to: pt(105 + side * 78, 36 + lift), control: pt(105 + side * 70, 52 + lift))
                tuft.addQuadCurve(to: pt(105 + side * 66, 98), control: pt(105 + side * 80, 74 + lift))
                tuft.closeSubpath()
                fig.fill(tuft, with: furGrad)
                fig.stroke(tuft, with: .color(accent.opacity(0.6)), lineWidth: 2 * scale)
            }

        case "roundPlush":
            for side in [-1.0 as CGFloat, 1.0] {
                let c = pt(105 + side * 54, 62 + lift)
                fig.fill(Path(ellipseIn: CGRect(x: c.x - 24 * scale, y: c.y - 26 * scale, width: 48 * scale, height: 52 * scale)), with: furGrad)
                fig.fill(Path(ellipseIn: CGRect(x: c.x - 12 * scale, y: c.y - 13 * scale, width: 24 * scale, height: 26 * scale)), with: .color(secondary.opacity(0.85)))
            }

        case "antenna":
            var stem = Path()
            stem.move(to: pt(105, 68))
            stem.addLine(to: pt(105, 36 + lift))
            fig.stroke(stem, with: .color(secondary), style: StrokeStyle(lineWidth: 5 * scale, lineCap: .round))
            let orb = pt(105, 30 + lift)
            let r = (9.5 + CGFloat(audioLevel) * 3.5) * scale
            fig.fill(Path(ellipseIn: CGRect(x: orb.x - r * 1.8, y: orb.y - r * 1.8, width: r * 3.6, height: r * 3.6)),
                     with: .radialGradient(Gradient(colors: [accent.opacity(0.65), .clear]), center: orb, startRadius: 0, endRadius: r * 1.8))
            fig.fill(Path(ellipseIn: CGRect(x: orb.x - r, y: orb.y - r, width: r * 2, height: r * 2)), with: .color(accent))

        default:
            break
        }
    }

    private func drawBody(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        primary: Color,
        secondary: Color,
        accent: Color,
        ink: Color
    ) {
        if spec.archetype == "visorBot" || spec.archetype == "orb" { return }
        var body = Path()
        body.move(to: pt(50, 182))
        body.addCurve(to: pt(105, 254), control1: pt(44, 236), control2: pt(68, 254))
        body.addCurve(to: pt(160, 182), control1: pt(142, 254), control2: pt(166, 236))
        body.closeSubpath()
        fig.fill(body, with: .color(secondary))

        // Chest ruff
        var ruff = Path()
        ruff.move(to: pt(76, 184))
        ruff.addQuadCurve(to: pt(134, 184), control: pt(105, 224))
        ruff.addQuadCurve(to: pt(76, 184), control: pt(105, 198))
        ruff.closeSubpath()
        fig.fill(ruff, with: .color(primary.opacity(0.95)))
    }

    private func drawHead(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        furGrad: GraphicsContext.Shading,
        primary: Color,
        secondary: Color,
        accent: Color,
        ink: Color
    ) {
        switch spec.archetype {
        case "visorBot":
            let shellRect = CGRect(x: pt(18, 56).x, y: pt(18, 56).y, width: 174 * scale, height: 158 * scale)
            fig.fill(Path(roundedRect: shellRect, cornerRadius: 40 * scale), with: furGrad)
            let visorRect = CGRect(x: pt(32, 72).x, y: pt(32, 72).y, width: 146 * scale, height: 122 * scale)
            fig.fill(Path(roundedRect: visorRect, cornerRadius: 28 * scale), with: .color(ink))
            fig.stroke(Path(roundedRect: visorRect, cornerRadius: 28 * scale), with: .color(accent.opacity(0.5)), lineWidth: 2 * scale)

        case "slime":
            var blob = Path()
            blob.move(to: pt(26, 166))
            blob.addCurve(to: pt(105, 62), control1: pt(22, 96), control2: pt(56, 62))
            blob.addCurve(to: pt(184, 166), control1: pt(154, 62), control2: pt(188, 96))
            blob.addCurve(to: pt(26, 166), control1: pt(182, 206), control2: pt(28, 206))
            blob.closeSubpath()
            fig.fill(blob, with: furGrad)
            // Gloss sheen
            let sheen = pt(64, 96)
            fig.fill(Path(ellipseIn: CGRect(x: sheen.x - 16 * scale, y: sheen.y - 8 * scale, width: 32 * scale, height: 16 * scale)),
                     with: .color(.white.opacity(0.35)))

        case "orb":
            let c = pt(105, 134)
            let r = 74 * scale
            fig.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                     with: .radialGradient(Gradient(colors: [primary, secondary, ink]), center: pt(88, 110), startRadius: 4 * scale, endRadius: r * 1.15))

        default:
            // Cheek fur tufts drawn seamlessly behind head using the same fur gradient (zero hard seam)
            if spec.archetype == "spiritFox" || spec.archetype == "catSpirit" {
                var leftTuft = Path()
                leftTuft.move(to: pt(34, 134))
                leftTuft.addQuadCurve(to: pt(20, 148), control: pt(24, 138))
                leftTuft.addQuadCurve(to: pt(42, 162), control: pt(28, 158))
                leftTuft.closeSubpath()
                fig.fill(leftTuft, with: furGrad)

                var rightTuft = Path()
                rightTuft.move(to: pt(176, 134))
                rightTuft.addQuadCurve(to: pt(190, 148), control: pt(186, 138))
                rightTuft.addQuadCurve(to: pt(168, 162), control: pt(182, 158))
                rightTuft.closeSubpath()
                fig.fill(rightTuft, with: furGrad)
            }

            // Concept C Spirit Fox / Owl / Cat / Plush sculpted head
            var head = Path()
            head.move(to: pt(28, 134))
            head.addCurve(to: pt(105, 66), control1: pt(28, 82), control2: pt(62, 66))
            head.addCurve(to: pt(182, 134), control1: pt(148, 66), control2: pt(182, 82))
            head.addCurve(to: pt(105, 198), control1: pt(182, 174), control2: pt(146, 196))
            head.addCurve(to: pt(28, 134), control1: pt(64, 196), control2: pt(28, 174))
            head.closeSubpath()
            fig.fill(head, with: furGrad)
        }
    }

    private func drawForeheadMark(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        accent: Color,
        t: TimeInterval
    ) {
        guard spec.markStyle != "none", spec.archetype != "visorBot" else { return }
        let glowScale: CGFloat = state.isActiveVoice ? 1.18 + CGFloat(audioLevel) * 0.25 : (motion ? 1.0 + 0.06 * CGFloat(sin(t * 3.0)) : 1.0)
        let center = pt(105, 92)
        // Soft cyan/accent rune halo
        let haloR = 16 * scale * glowScale
        fig.fill(
            Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)),
            with: .radialGradient(Gradient(colors: [accent.opacity(state.isActiveVoice ? 0.65 : 0.35), .clear]),
                                  center: center, startRadius: 0, endRadius: haloR)
        )

        switch spec.markStyle {
        case "diamondRune":
            var d = Path()
            d.move(to: pt(105, 81))
            d.addLine(to: pt(111, 93))
            d.addLine(to: pt(105, 103))
            d.addLine(to: pt(99, 93))
            d.closeSubpath()
            fig.fill(d, with: .color(accent))

        case "starPin":
            var s = Path()
            let outer = 9.5 * scale * glowScale
            let inner = 4.0 * scale * glowScale
            for i in 0..<8 {
                let r = i.isMultiple(of: 2) ? outer : inner
                let a = Double(i) * .pi / 4.0 - .pi / 2.0
                let p = CGPoint(x: center.x + CGFloat(cos(a)) * r, y: center.y + CGFloat(sin(a)) * r)
                if i == 0 { s.move(to: p) } else { s.addLine(to: p) }
            }
            s.closeSubpath()
            fig.fill(s, with: .color(accent))

        case "crescent":
            var moon = Path()
            moon.addArc(center: center, radius: 8.5 * scale, startAngle: .degrees(35), endAngle: .degrees(325), clockwise: false)
            moon.addArc(center: CGPoint(x: center.x + 4.5 * scale, y: center.y - 1.5 * scale), radius: 7.0 * scale, startAngle: .degrees(305), endAngle: .degrees(55), clockwise: true)
            moon.closeSubpath()
            fig.fill(moon, with: .color(accent))

        case "bolt":
            var b = Path()
            b.move(to: pt(108, 81))
            b.addLine(to: pt(99, 93))
            b.addLine(to: pt(105, 93))
            b.addLine(to: pt(102, 104))
            b.addLine(to: pt(112, 91))
            b.addLine(to: pt(106, 91))
            b.closeSubpath()
            fig.fill(b, with: .color(accent))

        case "heart":
            var h = Path()
            h.move(to: pt(105, 101))
            h.addCurve(to: pt(96, 89), control1: pt(97, 96), control2: pt(94, 92))
            h.addCurve(to: pt(105, 89), control1: pt(97, 84), control2: pt(103, 84))
            h.addCurve(to: pt(114, 89), control1: pt(107, 84), control2: pt(113, 84))
            h.addCurve(to: pt(105, 101), control1: pt(116, 92), control2: pt(113, 96))
            h.closeSubpath()
            fig.fill(h, with: .color(accent))

        default:
            break
        }
    }

    private func drawEyes(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        eyeColor: Color,
        accent: Color,
        ink: Color,
        t: TimeInterval
    ) {
        let blinkPhase = motion ? t.truncatingRemainder(dividingBy: 4.5) : 1.0
        let isBlinking = motion && blinkPhase > 4.34 && state != .speaking && state != .listening
        let happyArches = state == .speaking || celebration != nil

        for cx in [72.0 as CGFloat, 138.0] {
            let cy: CGFloat = 134

            if happyArches {
                // Concept C cheerful arched speaking eyes (^ ^)
                var arc = Path()
                arc.move(to: pt(cx - 17, cy + 2))
                arc.addQuadCurve(to: pt(cx + 17, cy + 2), control: pt(cx, cy - 20))
                let strokeColor = spec.archetype == "visorBot" ? eyeColor : ink
                fig.stroke(arc, with: .color(strokeColor), style: StrokeStyle(lineWidth: 6.5 * scale, lineCap: .round))
                continue
            }

            if state == .sleeping || isBlinking {
                var closed = Path()
                closed.move(to: pt(cx - 15, cy))
                closed.addQuadCurve(to: pt(cx + 15, cy), control: pt(cx, cy + (state == .sleeping ? 9 : 2)))
                let strokeColor = spec.archetype == "visorBot" ? eyeColor : ink
                fig.stroke(closed, with: .color(strokeColor), style: StrokeStyle(lineWidth: 5.0 * scale, lineCap: .round))
                continue
            }

            let gazeX: CGFloat = {
                guard motion else { return 0 }
                switch state {
                case .thinking: return 3.5
                case .searching: return CGFloat(sin(t * 2.5)) * 4.5
                case .listening: return CGFloat(sin(t * 1.4)) * 1.5
                default: return CGFloat(sin(t * 0.65) * sin(t * 0.27)) * 3.0
                }
            }()
            let gazeY: CGFloat = state == .thinking ? -3.0 : 0

            if spec.eyeStyle == "visor" || spec.archetype == "visorBot" {
                let rect = CGRect(x: pt(cx - 16 + gazeX, cy - 19 + gazeY).x,
                                  y: pt(cx - 16 + gazeX, cy - 19 + gazeY).y,
                                  width: 32 * scale, height: 38 * scale)
                fig.fill(Path(roundedRect: rect, cornerRadius: 12 * scale), with: .color(eyeColor))
                let glint = pt(cx - 5 + gazeX, cy - 8 + gazeY)
                fig.fill(Path(ellipseIn: CGRect(x: glint.x - 4.5 * scale, y: glint.y - 4.5 * scale, width: 9 * scale, height: 9 * scale)),
                         with: .color(.white.opacity(0.9)))
                continue
            }

            // Soulful luminous eyes (Concept C)
            let boost: CGFloat = state == .listening ? 1.07 + CGFloat(audioLevel) * 0.06 : (state == .curious ? 1.10 : 1.0)
            let outerCenter = pt(cx, cy)
            let rx = 16.0 * boost * scale
            let ry = (spec.eyeStyle == "almond" ? 15.0 : 19.0) * boost * scale
            fig.fill(Path(ellipseIn: CGRect(x: outerCenter.x - rx, y: outerCenter.y - ry, width: rx * 2, height: ry * 2)),
                     with: .color(ink))

            let irisCenter = pt(cx + gazeX * 0.55, cy + 2 + gazeY * 0.55)
            let irx = 11.2 * boost * scale
            let iry = (spec.eyeStyle == "almond" ? 10.5 : 13.0) * boost * scale
            fig.fill(Path(ellipseIn: CGRect(x: irisCenter.x - irx, y: irisCenter.y - iry, width: irx * 2, height: iry * 2)),
                     with: .color(eyeColor))

            let pupilCenter = pt(cx + gazeX, cy + gazeY)
            let pr = (state == .listening ? 6.8 : 6.0) * boost * scale
            fig.fill(Path(ellipseIn: CGRect(x: pupilCenter.x - pr, y: pupilCenter.y - pr, width: pr * 2, height: pr * 2)),
                     with: .color(ink))

            // Crisp catchlight
            let glint = pt(cx + 5 + gazeX * 0.3, cy - 8 + gazeY * 0.3)
            let gr = 4.6 * scale
            fig.fill(Path(ellipseIn: CGRect(x: glint.x - gr, y: glint.y - gr, width: gr * 2, height: gr * 2)),
                     with: .color(.white))
            if spec.eyeStyle == "sparkle" {
                let g2 = pt(cx - 5, cy + 7)
                fig.fill(Path(ellipseIn: CGRect(x: g2.x - 2.4 * scale, y: g2.y - 2.4 * scale, width: 4.8 * scale, height: 4.8 * scale)),
                         with: .color(.white.opacity(0.85)))
            }
        }
    }

    private func drawMouthAndCheeks(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        cheekColor: Color,
        accent: Color,
        ink: Color,
        t: TimeInterval
    ) {
        if spec.archetype != "visorBot" {
            // Soft cheeks
            for cx in [48.0 as CGFloat, 162.0] {
                let c = pt(cx, 154)
                fig.fill(Path(ellipseIn: CGRect(x: c.x - 10 * scale, y: c.y - 5.5 * scale, width: 20 * scale, height: 11 * scale)),
                         with: .color(cheekColor.opacity(state == .speaking ? 0.50 : 0.28)))
            }
            // Cute nose / owl beak
            var nose = Path()
            if spec.archetype == "owl" {
                nose.move(to: pt(98, 152))
                nose.addLine(to: pt(112, 152))
                nose.addLine(to: pt(105, 164))
                nose.closeSubpath()
                fig.fill(nose, with: .color(accent))
            } else {
                nose.move(to: pt(99, 155))
                nose.addQuadCurve(to: pt(111, 155), control: pt(105, 151.5))
                nose.addLine(to: pt(105, 162))
                nose.closeSubpath()
                fig.fill(nose, with: .color(ink))
            }
        }

        let strokeColor = spec.archetype == "visorBot" ? accent : ink
        switch state {
        case .speaking:
            let open = motion ? (0.45 + 0.55 * max(audioLevel, abs(sin(t * 9.0)) * 0.65)) : 0.7
            let rx = (10.0 + 4.5 * CGFloat(open)) * scale
            let ry = (6.5 + 6.5 * CGFloat(open)) * scale
            let mc = pt(105, 172)
            fig.fill(Path(ellipseIn: CGRect(x: mc.x - rx, y: mc.y - ry, width: rx * 2, height: ry * 2)), with: .color(ink))
            fig.fill(Path(ellipseIn: CGRect(x: mc.x - rx * 0.6, y: mc.y + ry * 0.1, width: rx * 1.2, height: ry * 0.65)),
                     with: .color(cheekColor))

        case .curious:
            let mc = pt(105, 172)
            fig.stroke(Path(ellipseIn: CGRect(x: mc.x - 6 * scale, y: mc.y - 7 * scale, width: 12 * scale, height: 14 * scale)),
                       with: .color(strokeColor), lineWidth: 3.2 * scale)

        case .concerned:
            var frown = Path()
            frown.move(to: pt(93, 175))
            frown.addQuadCurve(to: pt(117, 175), control: pt(105, 166))
            fig.stroke(frown, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.2 * scale, lineCap: .round))

        case .thinking, .working:
            var line = Path()
            line.move(to: pt(96, 172))
            line.addQuadCurve(to: pt(114, 170), control: pt(105, 175))
            fig.stroke(line, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.0 * scale, lineCap: .round))

        default:
            // Concept C classic 'w' fox smile (or simple smile for visorBot)
            var smile = Path()
            if spec.archetype == "visorBot" {
                smile.move(to: pt(88, 170))
                smile.addQuadCurve(to: pt(122, 170), control: pt(105, 182))
            } else {
                smile.move(to: pt(93, 168))
                smile.addQuadCurve(to: pt(105, 168), control: pt(99, 176))
                smile.addQuadCurve(to: pt(117, 168), control: pt(111, 176))
            }
            fig.stroke(smile, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.2 * scale, lineCap: .round, lineJoin: .round))
        }
    }

    private func drawTailOrWave(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        primary: Color,
        secondary: Color,
        accent: Color,
        t: TimeInterval
    ) {
        if state.isActiveVoice {
            // Concept C luminous glowing tail morphing into a live audio waveform across the bottom!
            let amp = (6.0 + CGFloat(audioLevel) * 18.0) * scale
            let phase = motion ? t * (state == .speaking ? 8.5 : 4.5) : 0.8
            var wave = Path()
            let steps = 36
            for i in 0...steps {
                let u = CGFloat(i) / CGFloat(steps)
                let x = pt(18 + u * 174, 0).x
                let envelope = sin(u * .pi)
                let yOffset = CGFloat(sin(Double(u) * .pi * 3.2 + phase)) * amp * envelope
                let y = pt(0, 218).y + yOffset
                if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                else { wave.addLine(to: CGPoint(x: x, y: y)) }
            }
            fig.stroke(wave, with: .color(accent.opacity(0.35)), style: StrokeStyle(lineWidth: 16 * scale, lineCap: .round))
            fig.stroke(
                wave,
                with: .linearGradient(Gradient(colors: [accent, secondary, primary]),
                                      startPoint: pt(18, 218), endPoint: pt(192, 218)),
                style: StrokeStyle(lineWidth: 7.5 * scale, lineCap: .round)
            )
            return
        }

        if spec.tailStyle == "waveFox" || spec.tailStyle == "catHook" {
            // Concept C luminous curling fox tail along the bottom
            let sway: CGFloat = motion ? CGFloat(sin(t * 1.8)) * 4.0 : 0
            var tail = Path()
            tail.move(to: pt(38, 232))
            tail.addCurve(to: pt(180, 228 + sway), control1: pt(62, 204 - sway), control2: pt(152, 210 + sway))
            tail.addCurve(to: pt(38, 232), control1: pt(162, 256), control2: pt(70, 260))
            tail.closeSubpath()
            fig.fill(
                tail,
                with: .linearGradient(
                    Gradient(colors: [accent, secondary, primary]),
                    startPoint: pt(38, 232),
                    endPoint: pt(180, 230)
                )
            )
        }
    }

    private func drawWings(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        primary: Color,
        secondary: Color,
        accent: Color,
        t: TimeInterval
    ) {
        let flap: CGFloat = motion ? CGFloat(sin(t * (state.isActiveVoice ? 6.0 : 2.0))) * 5.0 : 0
        for side in [-1.0 as CGFloat, 1.0] {
            var wing = Path()
            wing.move(to: pt(105 + side * 46, 176))
            wing.addQuadCurve(to: pt(105 + side * 90, 150 - flap), control: pt(105 + side * 82, 134 - flap))
            wing.addQuadCurve(to: pt(105 + side * 52, 216), control: pt(105 + side * 88, 200))
            wing.closeSubpath()
            fig.fill(wing, with: .color(secondary.opacity(0.9)))
            fig.stroke(wing, with: .color(accent.opacity(0.55)), lineWidth: 2 * scale)
        }
    }

    private func drawHalo(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        accent: Color,
        t: TimeInterval
    ) {
        let bob: CGFloat = motion ? CGFloat(sin(t * 2.4)) * 2.5 : 0
        let c = pt(105, 42 + bob)
        let ring = Path(ellipseIn: CGRect(x: c.x - 36 * scale, y: c.y - 9 * scale, width: 72 * scale, height: 18 * scale))
        fig.stroke(ring, with: .color(accent.opacity(0.9)), lineWidth: 4 * scale)
    }

    private func drawAccessory(
        _ fig: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        accent: Color,
        secondary: Color,
        ink: Color
    ) {
        switch spec.accessory {
        case "crown":
            var crown = Path()
            crown.move(to: pt(80, 74))
            crown.addLine(to: pt(85, 52))
            crown.addLine(to: pt(97, 63))
            crown.addLine(to: pt(105, 46))
            crown.addLine(to: pt(113, 63))
            crown.addLine(to: pt(125, 52))
            crown.addLine(to: pt(130, 74))
            crown.closeSubpath()
            fig.fill(crown, with: .color(Color(red: 1.0, green: 0.84, blue: 0.34)))
            fig.stroke(crown, with: .color(ink.opacity(0.45)), lineWidth: 1.8 * scale)

        case "glasses":
            for cx in [72.0 as CGFloat, 138.0] {
                let c = pt(cx, 134)
                fig.stroke(Path(ellipseIn: CGRect(x: c.x - 22 * scale, y: c.y - 22 * scale, width: 44 * scale, height: 44 * scale)),
                           with: .color(accent), lineWidth: 3.2 * scale)
            }
            var bridge = Path()
            bridge.move(to: pt(94, 134))
            bridge.addLine(to: pt(116, 134))
            fig.stroke(bridge, with: .color(accent), lineWidth: 3.2 * scale)

        case "scarf":
            var scarf = Path()
            scarf.move(to: pt(52, 186))
            scarf.addQuadCurve(to: pt(158, 186), control: pt(105, 206))
            scarf.addLine(to: pt(152, 204))
            scarf.addQuadCurve(to: pt(58, 204), control: pt(105, 222))
            scarf.closeSubpath()
            fig.fill(scarf, with: .color(accent))

        case "leaf":
            var leaf = Path()
            leaf.move(to: pt(105, 68))
            leaf.addQuadCurve(to: pt(126, 48), control: pt(106, 46))
            leaf.addQuadCurve(to: pt(105, 68), control: pt(128, 66))
            leaf.closeSubpath()
            fig.fill(leaf, with: .color(Color(red: 0.45, green: 0.88, blue: 0.52)))

        default:
            break
        }
    }

    private func drawMoodAccents(
        _ context: inout GraphicsContext,
        pt: (CGFloat, CGFloat) -> CGPoint,
        scale: CGFloat,
        accent: Color,
        secondary: Color,
        t: TimeInterval
    ) {
        if state == .thinking || celebration != nil {
            let spots: [(CGFloat, CGFloat, Double)] = [(32, 86, 0.0), (178, 88, 1.8), (170, 178, 3.6)]
            for (x, y, phase) in spots {
                let p = motion ? max(0, sin(t * 3.5 + phase)) : 0.8
                guard p > 0.1 else { continue }
                let c = pt(x, y)
                let r = 8.0 * scale * CGFloat(p)
                var star = Path()
                for i in 0..<8 {
                    let rad = i.isMultiple(of: 2) ? r : r * 0.3
                    let a = Double(i) * .pi / 4.0
                    let point = CGPoint(x: c.x + CGFloat(cos(a)) * rad, y: c.y + CGFloat(sin(a)) * rad)
                    if i == 0 { star.move(to: point) } else { star.addLine(to: point) }
                }
                star.closeSubpath()
                context.fill(star, with: .color(accent.opacity(0.92)))
            }
        }
        switch state {
        case .searching:
            // Luminous cyan radar/magnifying glass at top-right
            let c = pt(174 + (motion ? CGFloat(cos(t * 2.2)) * 4 : 0), 78 + (motion ? CGFloat(sin(t * 2.2)) * 3 : 0))
            let r = 10.5 * scale
            var handle = Path()
            handle.move(to: CGPoint(x: c.x + r * 0.72, y: c.y + r * 0.72))
            handle.addLine(to: CGPoint(x: c.x + r * 1.7, y: c.y + r * 1.7))
            context.stroke(handle, with: .color(accent), style: StrokeStyle(lineWidth: 4.0 * scale, lineCap: .round))
            let lens = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            context.fill(lens, with: .color(accent.opacity(0.28)))
            context.stroke(lens, with: .color(accent), lineWidth: 3.0 * scale)

        case .working:
            // Orbiting dual gears/sparks at top-right
            let c = pt(174, 80)
            var gear = context
            gear.translateBy(x: c.x, y: c.y)
            gear.rotate(by: .degrees(motion ? t * 75 : 22))
            var teeth = Path()
            for i in 0..<12 {
                let rad = i.isMultiple(of: 2) ? 12 * scale : 8.5 * scale
                let a = Double(i) * .pi / 6.0
                let p = CGPoint(x: CGFloat(cos(a)) * rad, y: CGFloat(sin(a)) * rad)
                if i == 0 { teeth.move(to: p) } else { teeth.addLine(to: p) }
            }
            teeth.closeSubpath()
            gear.fill(teeth, with: .color(accent))
            gear.fill(Path(ellipseIn: CGRect(x: -4 * scale, y: -4 * scale, width: 8 * scale, height: 8 * scale)), with: .color(.black.opacity(0.7)))

        case .writing:
            // Compact glowing typing bubble at top-right
            let box = CGRect(x: pt(150, 68).x, y: pt(150, 68).y, width: 38 * scale, height: 22 * scale)
            context.fill(Path(roundedRect: box, cornerRadius: 11 * scale), with: .color(.white.opacity(0.92)))
            for i in 0..<3 {
                let bounce = motion ? max(0, sin(t * 6 - Double(i) * 0.9)) : (i == 1 ? 1 : 0)
                let dot = CGPoint(x: box.minX + (9 + CGFloat(i) * 10) * scale, y: box.midY - CGFloat(bounce) * 3.0 * scale)
                context.fill(Path(ellipseIn: CGRect(x: dot.x - 3 * scale, y: dot.y - 3 * scale, width: 6 * scale, height: 6 * scale)),
                             with: .color(secondary))
            }

        case .concerned:
            // Little sweat drop on temple
            let slide = motion ? (t / 2.2).truncatingRemainder(dividingBy: 1) : 0.4
            let c = pt(168, 102 + CGFloat(slide) * 12)
            var drop = Path()
            drop.move(to: CGPoint(x: c.x, y: c.y - 10 * scale))
            drop.addQuadCurve(to: CGPoint(x: c.x + 6 * scale, y: c.y + 3 * scale), control: CGPoint(x: c.x + 5 * scale, y: c.y - 3 * scale))
            drop.addArc(center: CGPoint(x: c.x, y: c.y + 3 * scale), radius: 6 * scale, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
            drop.addQuadCurve(to: CGPoint(x: c.x, y: c.y - 10 * scale), control: CGPoint(x: c.x - 5 * scale, y: c.y - 3 * scale))
            context.fill(drop, with: .color(Color(red: 0.55, green: 0.85, blue: 1.0)))

        case .sleeping:
            // Floating minimal Z strokes
            for i in 0..<2 {
                let phase = motion ? (t / 2.4 + Double(i) * 0.5).truncatingRemainder(dividingBy: 1) : 0.3 + Double(i) * 0.35
                let c = pt(166 + CGFloat(phase) * 14, 96 - CGFloat(phase) * 28)
                let s = (7 + CGFloat(phase) * 4) * scale
                var z = Path()
                z.move(to: CGPoint(x: c.x - s, y: c.y - s))
                z.addLine(to: CGPoint(x: c.x + s, y: c.y - s))
                z.addLine(to: CGPoint(x: c.x - s, y: c.y + s))
                z.addLine(to: CGPoint(x: c.x + s, y: c.y + s))
                context.stroke(z, with: .color(accent.opacity(sin(phase * .pi) * 0.85)), style: StrokeStyle(lineWidth: 2.5 * scale, lineCap: .round, lineJoin: .round))
            }

        case .curious:
            // Tiny glowing question hook
            let c = pt(176, 80 + (motion ? CGFloat(sin(t * 3)) * 3 : 0))
            var q = Path()
            q.addArc(center: CGPoint(x: c.x, y: c.y - 4 * scale), radius: 6.5 * scale, startAngle: .degrees(190), endAngle: .degrees(40), clockwise: false)
            q.addLine(to: CGPoint(x: c.x, y: c.y + 6 * scale))
            context.stroke(q, with: .color(accent), style: StrokeStyle(lineWidth: 3.5 * scale, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: c.x - 2.2 * scale, y: c.y + 10 * scale, width: 4.4 * scale, height: 4.4 * scale)), with: .color(accent))

        default:
            break
        }
    }

    // MARK: - True OLED Black Watch Always-On Display Wireframe

    private func drawAlwaysOnWireframe(in context: inout GraphicsContext, size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
        let scale = min(size.width / Self.refW, size.height / Self.refH) * 1.02
        let ox = (size.width - Self.refW * scale) * 0.5
        let oy = (size.height - Self.refH * scale) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * scale, y: oy + y * scale) }

        let accent = palette.color(palette.accent, fallback: Color(red: 0.36, green: 0.91, blue: 0.86))
        let line = StrokeStyle(lineWidth: 2.2 * scale, lineCap: .round, lineJoin: .round)

        // Dim silhouette ears + head outline
        if spec.earStyle == "tallFox" || spec.earStyle == "cat" {
            for side in [-1.0 as CGFloat, 1.0] {
                var ear = Path()
                ear.move(to: pt(105 + side * 72, 106))
                ear.addQuadCurve(to: pt(105 + side * 69, 24), control: pt(105 + side * 90, 42))
                ear.addQuadCurve(to: pt(105 + side * 20, 80), control: pt(105 + side * 40, 38))
                context.stroke(ear, with: .color(accent.opacity(0.42)), style: line)
            }
        }
        var head = Path()
        head.move(to: pt(30, 136))
        head.addCurve(to: pt(105, 68), control1: pt(30, 84), control2: pt(64, 68))
        head.addCurve(to: pt(180, 136), control1: pt(146, 68), control2: pt(180, 84))
        head.addCurve(to: pt(105, 198), control1: pt(180, 174), control2: pt(146, 196))
        head.addCurve(to: pt(30, 136), control1: pt(64, 196), control2: pt(30, 174))
        context.stroke(head, with: .color(.white.opacity(0.24)), style: line)

        // Forehead rune outline
        var rune = Path()
        rune.move(to: pt(105, 84))
        rune.addLine(to: pt(110, 94))
        rune.addLine(to: pt(105, 102))
        rune.addLine(to: pt(100, 94))
        rune.closeSubpath()
        context.stroke(rune, with: .color(accent.opacity(0.55)), style: line)

        // Sleepy closed eyes
        for cx in [72.0 as CGFloat, 138.0] {
            var arc = Path()
            arc.move(to: pt(cx - 14, 134))
            arc.addQuadCurve(to: pt(cx + 14, 134), control: pt(cx, 144))
            context.stroke(arc, with: .color(.white.opacity(0.36)), style: line)
        }

        // Tail curve
        var tail = Path()
        tail.move(to: pt(44, 230))
        tail.addQuadCurve(to: pt(166, 230), control: pt(105, 214))
        context.stroke(tail, with: .color(accent.opacity(0.34)), style: line)
    }
}

/// Multi-state host-downloaded PNG sprite mascot renderer (supports both full-screen Watch and Cantrip avatar).
struct CantripSpriteMascotRenderer {
    let sprite: CantripDecodedSpriteMascot
    let state: CantripDynamicMascotState
    let layout: CantripDynamicMascotLayout
    let time: TimeInterval
    let audioLevel: Double
    let motion: Bool
    let isAlwaysOn: Bool
    let dark: Bool
    /// Forces a pure `#000000` OLED backdrop behind transparent sprite cutouts (used by Pendant Always-On).
    var pureBlackOLED: Bool = false

    func draw(in context: inout GraphicsContext, size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        if isAlwaysOn {
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
            if let img = sprite.frame(for: .sleeping, blinking: true) {
                var dimmed = context
                dimmed.opacity = 0.28
                drawImageFramed(img, in: &dimmed, size: size)
            }
            return
        }

        let t = motion ? time : 1.0
        let blinking = motion && t.truncatingRemainder(dividingBy: 4.8) > 4.65 && state != .speaking && state != .sleeping
        guard let image = sprite.frame(for: state, blinking: blinking) else { return }

        let pal = sprite.palette
        let bgTop = pal.map { $0.color($0.bgTop, fallback: Color(red: 0.10, green: 0.14, blue: 0.24)) }
            ?? (dark ? Color(red: 0.14, green: 0.11, blue: 0.24) : Color(red: 0.94, green: 0.92, blue: 0.99))
        let bgBottom = pal.map { $0.color($0.bgBottom, fallback: .black) } ?? (dark ? .black : Color(red: 0.86, green: 0.84, blue: 0.96))
        let accent = pal.map { $0.color($0.accent, fallback: Color(red: 0.36, green: 0.91, blue: 0.86)) }
            ?? Color(red: 0.36, green: 0.91, blue: 0.86)

        if layout == .avatar {
            let s = min(size.width, size.height)
            let circle = Path(ellipseIn: CGRect(x: (size.width - s) * 0.5, y: (size.height - s) * 0.5, width: s, height: s))
            context.clip(to: circle)
            context.fill(
                circle,
                with: .radialGradient(
                    Gradient(colors: [bgTop, bgTop.opacity(0.6), bgBottom]),
                    center: CGPoint(x: size.width * 0.5, y: size.height * 0.48),
                    startRadius: 0,
                    endRadius: s * 0.65
                )
            )
        } else if pureBlackOLED {
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
        } else {
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .radialGradient(
                    Gradient(colors: [bgTop, bgTop.opacity(0.45), bgBottom]),
                    center: CGPoint(x: size.width * 0.5, y: size.height * 0.52),
                    startRadius: 0,
                    endRadius: max(size.width, size.height) * 0.72
                )
            )
            if state.isActiveVoice || state.isBusy {
                let pulse = motion ? (0.14 + 0.16 * audioLevel + 0.05 * sin(t * 4.0)) : 0.18
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.52)
                let radius = max(size.width, size.height) * (0.46 + CGFloat(audioLevel) * 0.08)
                context.fill(
                    Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                    with: .radialGradient(Gradient(colors: [accent.opacity(pulse), .clear]),
                                          center: center, startRadius: 0, endRadius: radius)
                )
            }
        }

        let breathe = motion ? sin(t * 2.0 * .pi / (state == .sleeping ? 4.8 : 3.2)) : 0
        let tilt: Double = {
            guard motion else { return 0 }
            switch state {
            case .thinking, .searching: return 3.2 * sin(t * 2.2)
            case .listening: return 2.2 + 1.1 * sin(t * 2.0)
            case .speaking: return 1.8 * sin(t * 3.2)
            case .curious: return -4.5
            case .sleeping: return 2.8
            default: return 1.2 * sin(t * 1.1)
            }
        }()
        var fig = context
        fig.translateBy(x: size.width * 0.5, y: size.height * 0.55)
        fig.rotate(by: .degrees(tilt))
        fig.scaleBy(x: 1.0 - CGFloat(breathe) * 0.008, y: 1.0 + CGFloat(breathe) * 0.01)
        fig.translateBy(x: -size.width * 0.5, y: -size.height * 0.55)
        drawImageFramed(image, in: &fig, size: size)

        if state.isActiveVoice && layout == .fullscreen {
            let amp = (6.0 + CGFloat(audioLevel) * 16.0)
            let phase = motion ? t * 7.0 : 0.5
            var wave = Path()
            for i in 0...32 {
                let u = CGFloat(i) / 32.0
                let x = size.width * (0.1 + u * 0.8)
                let y = size.height * 0.84 + CGFloat(sin(Double(u) * .pi * 3.0 + phase)) * amp * sin(u * .pi)
                if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                else { wave.addLine(to: CGPoint(x: x, y: y)) }
            }
            context.stroke(wave, with: .color(accent.opacity(0.32)), style: StrokeStyle(lineWidth: 11, lineCap: .round))
            context.stroke(wave, with: .color(accent.opacity(0.88)), style: StrokeStyle(lineWidth: 5, lineCap: .round))
        }

        if layout == .fullscreen && !pureBlackOLED {
            let scrimHeight = size.height * 0.18
            context.fill(
                Path(CGRect(x: 0, y: 0, width: size.width, height: scrimHeight)),
                with: .linearGradient(
                    Gradient(colors: [Color.black.opacity(0.54), .clear]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: scrimHeight)
                )
            )
        }
    }

    private func drawImageFramed(_ image: CGImage, in context: inout GraphicsContext, size: CGSize) {
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        guard iw > 0, ih > 0 else { return }
        let ratio = layout == .fullscreen
            ? min(size.width / iw, size.height / ih) * 1.02
            : min(size.width / iw, size.height / ih) * 1.06
        let w = iw * ratio, h = ih * ratio
        let rect = CGRect(x: (size.width - w) * 0.5, y: (size.height - h) * 0.5, width: w, height: h)
        context.draw(Image(decorative: image, scale: 1), in: rect)
    }
}

/// Palette-matched loading placeholder drawn while a custom `kind == "sprite"` pack downloads
/// its PNG frames — ensures custom sprites never flash Concept C Luma as a substitute.
struct CantripSpriteMascotPlaceholderRenderer {
    let palette: CantripHostMascotPalette?
    let layout: CantripDynamicMascotLayout
    let time: TimeInterval
    let motion: Bool
    let dark: Bool

    func draw(in context: inout GraphicsContext, size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        let bgTop = palette.map { $0.color($0.bgTop, fallback: Color(red: 0.14, green: 0.14, blue: 0.18)) }
            ?? (dark ? Color(red: 0.14, green: 0.14, blue: 0.18) : Color(red: 0.92, green: 0.92, blue: 0.95))
        let bgBottom = palette.map { $0.color($0.bgBottom, fallback: .black) } ?? (dark ? .black : Color(red: 0.84, green: 0.84, blue: 0.88))
        let accent = palette.map { $0.color($0.accent, fallback: .white.opacity(0.65)) } ?? .white.opacity(0.65)
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let s = min(size.width, size.height)

        if layout == .avatar {
            let circle = Path(ellipseIn: CGRect(x: center.x - s * 0.5, y: center.y - s * 0.5, width: s, height: s))
            context.clip(to: circle)
            context.fill(
                circle,
                with: .radialGradient(
                    Gradient(colors: [bgTop, bgBottom]),
                    center: center, startRadius: 0, endRadius: s * 0.6
                )
            )
        } else {
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .radialGradient(
                    Gradient(colors: [bgTop, bgBottom]),
                    center: center, startRadius: 0, endRadius: max(size.width, size.height) * 0.65
                )
            )
        }

        let pulse = motion ? 0.55 + 0.35 * sin(time * 3.2) : 0.72
        let r = s * 0.18 * CGFloat(0.92 + 0.12 * pulse)
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
            with: .radialGradient(
                Gradient(colors: [accent.opacity(0.55 * pulse), .clear]),
                center: center, startRadius: 0, endRadius: r
            )
        )
    }
}

/// SwiftUI view wrapping `CantripDynamicMascotRenderer` (vector packs including Luma) or
/// `CantripSpriteMascotRenderer` (multi-state PNG packs).
struct CantripDynamicMascotView: View {
    let summary: CantripHostMascotSummary
    let sprite: CantripDecodedSpriteMascot?
    let state: CantripDynamicMascotState
    let layout: CantripDynamicMascotLayout
    var audioLevel: Double = 0
    var isAlwaysOn: Bool = false
    var frameTime: TimeInterval? = nil
    var celebration: TimeInterval? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let animates = frameTime == nil && !reduceMotion && !isAlwaysOn
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animates)) { timeline in
            let now = frameTime ?? timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                if let sprite {
                    CantripSpriteMascotRenderer(
                        sprite: sprite,
                        state: state,
                        layout: layout,
                        time: now,
                        audioLevel: audioLevel,
                        motion: animates,
                        isAlwaysOn: isAlwaysOn,
                        dark: colorScheme == .dark
                    ).draw(in: &context, size: size)
                } else if summary.isSprite {
                    CantripSpriteMascotPlaceholderRenderer(
                        palette: summary.palette,
                        layout: layout,
                        time: now,
                        motion: animates,
                        dark: colorScheme == .dark
                    ).draw(in: &context, size: size)
                } else {
                    CantripDynamicMascotRenderer(
                        spec: summary.vectorSpec ?? .luma,
                        palette: summary.palette ?? .luma,
                        state: state,
                        layout: layout,
                        time: now,
                        audioLevel: audioLevel,
                        motion: animates,
                        isAlwaysOn: isAlwaysOn,
                        celebration: celebration
                    ).draw(in: &context, size: size)
                }
            }
        }
    }
}
