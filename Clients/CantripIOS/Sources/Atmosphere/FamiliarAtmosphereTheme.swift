import SwiftUI

// MARK: - Option B · Atmosphere Visual System (WCAG AA Dark + Light)

enum FamiliarAmbientDomain: String, Equatable, Sendable {
    case home
    case team
    case spaces
    case connect
    case finance
    case travel
    case growth
    case smartHome

    static func resolve(tab: FamiliarAtmosphereTab, agentName: String? = nil) -> Self {
        if let name = agentName?.lowercased() {
            if name.contains("finance") || name.contains("bill") || name.contains("budget") { return .finance }
            if name.contains("travel") || name.contains("flight") || name.contains("trip") { return .travel }
            if name.contains("growth") || name.contains("ops") || name.contains("market") { return .growth }
            if name.contains("home") || name.contains("smart") || name.contains("lab") { return .smartHome }
        }
        switch tab {
        case .home: return .home
        case .team: return .team
        case .spaces: return .spaces
        case .connect: return .connect
        }
    }

    var primaryGlow: Color {
        switch self {
        case .home: return Color(red: 0.56, green: 0.34, blue: 0.96)
        case .team: return Color(red: 0.64, green: 0.31, blue: 0.94)
        case .spaces: return Color(red: 0.32, green: 0.56, blue: 0.96)
        case .connect: return Color(red: 0.19, green: 0.72, blue: 0.78)
        case .finance: return Color(red: 0.16, green: 0.74, blue: 0.56)
        case .travel: return Color(red: 0.22, green: 0.62, blue: 0.96)
        case .growth: return Color(red: 0.94, green: 0.46, blue: 0.32)
        case .smartHome: return Color(red: 0.45, green: 0.44, blue: 0.95)
        }
    }

    var secondaryGlow: Color {
        switch self {
        case .home: return Color(red: 0.16, green: 0.64, blue: 0.66)
        case .team: return Color(red: 0.20, green: 0.70, blue: 0.64)
        case .spaces: return Color(red: 0.58, green: 0.36, blue: 0.92)
        case .connect: return Color(red: 0.54, green: 0.34, blue: 0.94)
        case .finance: return Color(red: 0.28, green: 0.48, blue: 0.88)
        case .travel: return Color(red: 0.52, green: 0.38, blue: 0.92)
        case .growth: return Color(red: 0.62, green: 0.30, blue: 0.92)
        case .smartHome: return Color(red: 0.18, green: 0.68, blue: 0.76)
        }
    }
}

enum FamiliarAtmosphereTheme {
    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.047, green: 0.063, blue: 0.125) // #0C1020
            : Color(red: 0.953, green: 0.961, blue: 0.988) // #F3F5FC
    }

    static func glassCard(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.102, green: 0.125, blue: 0.212).opacity(0.76)
            : Color.white.opacity(0.84)
    }

    static func glassElevated(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.125, green: 0.153, blue: 0.255).opacity(0.86)
            : Color.white.opacity(0.94)
    }

    static func glassDock(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.090, green: 0.114, blue: 0.196).opacity(0.90)
            : Color.white.opacity(0.94)
    }

    static func glassBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.12)
            : Color(red: 0.12, green: 0.16, blue: 0.30).opacity(0.11)
    }

    static func subtleDivider(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color(red: 0.12, green: 0.16, blue: 0.30).opacity(0.08)
    }

    static func primaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.96, green: 0.97, blue: 1.0)
            : Color(red: 0.075, green: 0.095, blue: 0.165)
    }

    static func secondaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.72, green: 0.76, blue: 0.87)
            : Color(red: 0.31, green: 0.36, blue: 0.49)
    }

    static func mutedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.56, green: 0.61, blue: 0.74)
            : Color(red: 0.40, green: 0.45, blue: 0.57)
    }

    /// Signature violet-magenta user bubble gradient (WCAG AA >= 5.5:1 contrast with white text
    /// across the entire gradient in both dark and light modes, distinct from Cantrip blue).
    static let userBubbleGradient = LinearGradient(
        colors: [
            Color(red: 0.427, green: 0.157, blue: 0.851), // #6D28D9 (6.8:1 with white)
            Color(red: 0.545, green: 0.184, blue: 0.788), // #8B2FC9 (5.5:1 with white)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let accentViolet = Color(red: 0.66, green: 0.46, blue: 0.99)
    static let accentEmerald = Color(red: 0.24, green: 0.82, blue: 0.62)
    static let accentAmber = Color(red: 0.96, green: 0.74, blue: 0.38)
    static let accentSky = Color(red: 0.38, green: 0.73, blue: 0.98)
    static let accentCoral = Color(red: 0.96, green: 0.52, blue: 0.38)

    /// Scheme-aware WCAG AA (>= 5.2:1 on light glass, >= 6:1 on midnight glass) accent tokens.
    static func violet(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? accentViolet : Color(red: 0.427, green: 0.157, blue: 0.851) // #6D28D9
    }

    static func emerald(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? accentEmerald : Color(red: 0.051, green: 0.478, blue: 0.337) // #0D7A56
    }

    static func amber(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? accentAmber : Color(red: 0.604, green: 0.345, blue: 0.016) // #9A5804
    }

    static func sky(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? accentSky : Color(red: 0.012, green: 0.412, blue: 0.631) // #0369A1
    }

    static func coral(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? accentCoral : Color(red: 0.761, green: 0.255, blue: 0.047) // #C2410C
    }

    static func pillActiveFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.56, green: 0.41, blue: 0.95).opacity(0.32)
            : Color(red: 0.427, green: 0.157, blue: 0.851).opacity(0.14)
    }

    static func pillActiveText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.94, green: 0.91, blue: 1.0)
            : Color(red: 0.33, green: 0.12, blue: 0.68)
    }

    static func toneColor(_ tone: String?, for scheme: ColorScheme = .dark) -> Color {
        switch tone?.lowercased() {
        case "positive", "green", "connected": return emerald(scheme)
        case "warning", "amber", "needs_auth": return amber(scheme)
        case "accent", "violet": return violet(scheme)
        case "coral", "error", "degraded": return coral(scheme)
        default: return sky(scheme)
        }
    }

    static func hexColor(_ hex: String?) -> Color {
        CantripAgentStyle.accentColor(hex)
    }

    static func canvasAtmosphereCSS(accentHex: String, isDark: Bool) -> String {
        let accent = CantripSpaceKit.sanitizeHex(accentHex) ?? "#A855F7"
        if isDark {
            return """
            :root {
              --atm-bg: transparent;
              --atm-canvas: #0C1020;
              --atm-glass: rgba(26, 32, 54, 0.72);
              --atm-glass-elevated: rgba(34, 42, 70, 0.86);
              --atm-border: rgba(255, 255, 255, 0.12);
              --atm-text: #F4F7FF;
              --atm-muted: #9AA6C7;
              --atm-accent: \(accent);
              --atm-emerald: #3DD19E;
              --atm-amber: #F5BD61;
              --atm-radius: 16px;
            }
            html, body {
              margin: 0; padding: 0; background: transparent !important;
              color: var(--atm-text);
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
              -webkit-font-smoothing: antialiased;
            }
            """
        } else {
            return """
            :root {
              --atm-bg: transparent;
              --atm-canvas: #F3F5FC;
              --atm-glass: rgba(255, 255, 255, 0.88);
              --atm-glass-elevated: rgba(255, 255, 255, 0.96);
              --atm-border: rgba(20, 30, 62, 0.12);
              --atm-text: #14192A;
              --atm-muted: #505B7A;
              --atm-accent: \(accent);
              --atm-emerald: #138B62;
              --atm-amber: #B76E12;
              --atm-radius: 16px;
            }
            html, body {
              margin: 0; padding: 0; background: transparent !important;
              color: var(--atm-text);
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
              -webkit-font-smoothing: antialiased;
            }
            """
        }
    }
}

struct FamiliarAtmosphereBackdrop: View {
    let domain: FamiliarAmbientDomain
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            FamiliarAtmosphereTheme.canvas(colorScheme)

            RadialGradient(
                colors: [
                    domain.primaryGlow.opacity(colorScheme == .dark ? 0.24 : 0.14),
                    .clear,
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 460
            )

            RadialGradient(
                colors: [
                    domain.secondaryGlow.opacity(colorScheme == .dark ? 0.18 : 0.10),
                    .clear,
                ],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 420
            )

            RadialGradient(
                colors: [
                    domain.primaryGlow.opacity(colorScheme == .dark ? 0.12 : 0.06),
                    .clear,
                ],
                center: .bottom,
                startRadius: 30,
                endRadius: 400
            )
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: domain)
    }
}

struct FamiliarGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var elevated: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(elevated ? FamiliarAtmosphereTheme.glassElevated(colorScheme) : FamiliarAtmosphereTheme.glassCard(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1)
            )
    }
}

extension View {
    func familiarGlassCard(cornerRadius: CGFloat = 18, elevated: Bool = false) -> some View {
        modifier(FamiliarGlassCardModifier(cornerRadius: cornerRadius, elevated: elevated))
    }
}
